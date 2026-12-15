package syncpostgres

import (
	"bytes"
	"context"
	"database/sql"
	"errors"
	"image"
	"image/png"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/momobox/backend/internal/processing"
)

func processingImage(t *testing.T) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := png.Encode(&b, image.NewRGBA(image.Rect(0, 0, 20, 20))); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}
func TestPostgresMediaRetriesTombstonesAndOCR(t *testing.T) {
	f := newImportPostgresFixture(t)
	f.exec(t, `INSERT INTO products(id,family_id,name) VALUES($1::uuid,$2::uuid,'item')`, importProduct, importFamily)
	s := processing.New(f.db, processing.AIConfig{})
	u := processing.Upload{ID: importPlan, EntityType: "product", EntityID: importProduct, MediaType: "instruction_image", Content: processingImage(t)}
	a, err := s.Upload(f.ctx, importFamily, importUser, u)
	if err != nil {
		t.Fatal(err)
	}
	b, err := s.Upload(f.ctx, importFamily, importUser, u)
	if err != nil || a.SHA256 != b.SHA256 || !bytes.Equal(a.Content, b.Content) {
		t.Fatalf("retry changed upload: %v", err)
	}
	if _, err := s.Get(f.ctx, importUser, u.ID); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("cross-family media exposed", err)
	}

	listed, listErr := s.List(f.ctx, importFamily, "product", importProduct, "")
	if listErr != nil || len(listed) != 1 || len(listed[0].Content) != 0 {
		t.Fatalf("bad metadata page: %#v %v", listed, listErr)
	}
	if err := s.Reassign(f.ctx, importFamily, u.ID, importBatch); !errors.Is(err, processing.ErrConflict) {
		t.Fatal("product-to-product move accepted", err)
	}
	u.Content = []byte("different")
	if _, err := s.Upload(f.ctx, importFamily, importUser, u); !errors.Is(err, processing.ErrConflict) {
		t.Fatal("UUID reuse accepted", err)
	}
	calls := 0
	s.OCR = func(context.Context, []byte) (string, error) { calls++; return "包装文字", nil }
	for i := 0; i < 2; i++ {
		a, err = s.RunOCR(f.ctx, importFamily, u.ID)
		if err != nil || a.OCRStatus != "complete" || a.OCRText != "包装文字" {
			t.Fatalf("OCR failed: %#v %v", a, err)
		}
	}
	if calls != 1 {
		t.Fatal("completed OCR repeated")
	}
	if err := s.Delete(f.ctx, importFamily, u.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.RunOCR(f.ctx, importFamily, u.ID); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("deleted media OCR accepted", err)
	}
	u.Content = processingImage(t)
	if _, err := s.Upload(f.ctx, importFamily, importUser, u); !errors.Is(err, processing.ErrConflict) {
		t.Fatal("delete resurrected", err)
	}
	u.ID = importBatch
	if err := s.Delete(f.ctx, importFamily, u.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Upload(f.ctx, importFamily, importUser, u); !errors.Is(err, processing.ErrConflict) {
		t.Fatal("delete before upload resurrected", err)
	}
}

func TestPostgresProductMediaBackfillFrom0012(t *testing.T) {
	f := newImportPostgresFixtureThrough(t, "0012")
	f.exec(t, `INSERT INTO products(id,family_id,name) VALUES($1,$2,'item')`, importProduct, importFamily)
	s := processing.New(f.db, processing.AIConfig{})
	upload := processing.Upload{ID: importPlan, EntityType: "product", EntityID: importProduct,
		MediaType: "instruction_image", Content: processingImage(t), OCRText: "sample"}
	original, err := s.Upload(f.ctx, importFamily, importUser, upload)
	if err != nil {
		t.Fatal(err)
	}
	upload.ID = importBatch
	if _, err := s.Upload(f.ctx, importFamily, importUser, upload); err != nil {
		t.Fatal(err)
	}
	if err := s.Delete(f.ctx, importFamily, importBatch); err != nil {
		t.Fatal(err)
	}
	upload.ID, upload.EntityType, upload.EntityID = importCategory, "intake_draft", importCategory
	if _, err := s.Upload(f.ctx, importFamily, importUser, upload); err != nil {
		t.Fatal(err)
	}

	f.applyMigration(t, "../../../migrations/0013_product_media_sync.sql")
	page, err := s.ProductMediaChanges(f.ctx, importFamily, 0)
	if err != nil || len(page.Assets) != 2 || page.HasMore || page.NextCursor != page.Assets[1].Cursor {
		t.Fatalf("unexpected backfill count=%d more=%t err=%v", len(page.Assets), page.HasMore, err)
	}
	byID := make(map[string]processing.MediaChange)
	for _, change := range page.Assets {
		byID[change.ID] = change
		if len(change.Content) != 0 || change.Cursor <= 0 {
			t.Fatal("backfill must return metadata with a positive cursor")
		}
	}
	if byID[importPlan].OCRText != "sample" || byID[importPlan].DeletedAt != nil ||
		byID[importBatch].DeletedAt == nil || byID[importBatch].OCRText != "" {
		t.Fatal("backfill did not preserve OCR and deletion status")
	}
	stored, err := s.Get(f.ctx, importFamily, importPlan)
	if err != nil || !bytes.Equal(stored.Content, original.Content) || stored.SHA256 != original.SHA256 {
		t.Fatalf("upgrade changed stored image: %v", err)
	}
	if err := s.Reassign(f.ctx, importFamily, importCategory, importProduct); err != nil {
		t.Fatal(err)
	}
	next, err := s.ProductMediaChanges(f.ctx, importFamily, page.NextCursor)
	if err != nil || len(next.Assets) != 1 || next.Assets[0].ID != importCategory ||
		next.Assets[0].EntityID != importProduct || next.NextCursor <= page.NextCursor {
		t.Fatalf("draft assignment missing after backfill: %v", err)
	}
}

func TestPostgresProductMediaDeltaPaginationAndCommitOrder(t *testing.T) {
	f := newImportPostgresFixture(t)
	f.exec(t, `INSERT INTO products(id,family_id,name) VALUES($1,$2,'item')`, importProduct, importFamily)
	f.exec(t, `
INSERT INTO media_assets(family_id,id,entity_type,entity_id,media_type,source_sha256,content,size_bytes,created_by)
SELECT $1,md5(n::text)::uuid,'product',$2,'product_image',repeat('a',64),'abc'::bytea,3,$3
FROM generate_series(1,51) n`, importFamily, importProduct, importUser)
	s := processing.New(f.db, processing.AIConfig{})
	first, err := s.ProductMediaChanges(f.ctx, importFamily, 0)
	if err != nil || len(first.Assets) != 50 || !first.HasMore || len(first.Assets[0].Content) != 0 {
		t.Fatalf("first page invalid: count=%d more=%t err=%v", len(first.Assets), first.HasMore, err)
	}
	second, err := s.ProductMediaChanges(f.ctx, importFamily, first.NextCursor)
	if err != nil || len(second.Assets) != 1 || second.HasMore || second.NextCursor <= first.NextCursor {
		t.Fatalf("second page invalid: %#v %v", second, err)
	}
	empty, err := s.ProductMediaChanges(f.ctx, importFamily, second.NextCursor)
	if err != nil || len(empty.Assets) != 0 || empty.NextCursor != second.NextCursor {
		t.Fatalf("unchanged pull invalid: %#v %v", empty, err)
	}
	foreign, err := s.ProductMediaChanges(f.ctx, importUser, 0)
	if err != nil || len(foreign.Assets) != 0 {
		t.Fatalf("media leaked across families: %#v %v", foreign, err)
	}

	id := first.Assets[0].ID
	tx, err := f.db.BeginTx(f.ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(f.ctx, `UPDATE media_assets SET ocr_status='complete',ocr_text='new' WHERE id=$1`, id); err != nil {
		t.Fatal(err)
	}
	blocked, cancel := context.WithTimeout(f.ctx, 150*time.Millisecond)
	defer cancel()
	if err := s.Delete(blocked, importFamily, second.Assets[0].ID); err == nil {
		t.Fatal("second writer committed ahead of the first media revision")
	}
	if err := tx.Commit(); err != nil {
		t.Fatal(err)
	}
	if err := s.Delete(f.ctx, importFamily, second.Assets[0].ID); err != nil {
		t.Fatal(err)
	}
	changed, err := s.ProductMediaChanges(f.ctx, importFamily, second.NextCursor)
	if err != nil || len(changed.Assets) != 2 ||
		changed.Assets[0].ID != id || changed.Assets[0].OCRText != "new" ||
		changed.Assets[1].DeletedAt == nil || changed.Assets[1].Cursor <= changed.Assets[0].Cursor {
		t.Fatalf("changes after saved cursor invalid: %#v %v", changed, err)
	}
	if err := s.Delete(f.ctx, importFamily, second.Assets[0].ID); err != nil {
		t.Fatal(err)
	}
	unchanged, err := s.ProductMediaChanges(f.ctx, importFamily, changed.NextCursor)
	if err != nil || len(unchanged.Assets) != 0 {
		t.Fatalf("repeated delete emitted another change: %#v %v", unchanged, err)
	}
}

func TestPostgresOCRFailureRetryAndDeleteRace(t *testing.T) {
	f := newImportPostgresFixture(t)
	s := processing.New(f.db, processing.AIConfig{})
	u := processing.Upload{ID: importPlan, EntityType: "intake_draft", EntityID: importProduct, MediaType: "product_image", Content: processingImage(t)}
	if _, err := s.Upload(f.ctx, importFamily, importUser, u); err != nil {
		t.Fatal(err)
	}
	s.OCR = func(context.Context, []byte) (string, error) { return "", errors.New("sensitive output") }
	a, err := s.RunOCR(f.ctx, importFamily, u.ID)
	if err != nil || a.OCRStatus != "failed" || strings.Contains(*a.OCRError, "sensitive") {
		t.Fatal("failure not persisted/sanitized", err)
	}
	s.OCR = func(ctx context.Context, _ []byte) (string, error) {
		if err := s.Delete(ctx, importFamily, u.ID); err != nil {
			t.Fatal(err)
		}
		return "must not resurrect", nil
	}
	if _, err := s.RunOCR(f.ctx, importFamily, u.ID); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("OCR revived deleted media", err)
	}
}
func TestPostgresOperationHistoryReadOnlyStablePagination(t *testing.T) {
	f := newImportPostgresFixture(t)
	s := processing.New(f.db, processing.AIConfig{})
	f.exec(t, `INSERT INTO products(id,family_id,name) VALUES($1::uuid,$2::uuid,'item')`, importProduct, importFamily)
	f.exec(t, `INSERT INTO product_batches(id,family_id,product_id,quantity,initial_quantity) VALUES($1::uuid,$2::uuid,$3::uuid,7,10)`, importBatch, importFamily, importProduct)
	insert := func(op string) {
		f.exec(t, `INSERT INTO consumption_records(family_id,batch_id,product_id,record_type,quantity_change,operation_id,idempotency_key,created_by_user_id,device_id) VALUES($1::uuid,$2::uuid,$3::uuid,'consume',-1,$4::uuid,$4,$5::uuid,$6::uuid)`, importFamily, importBatch, importProduct, op, importUser, importDevice)
	}
	insert(importPlan)
	insert(importCategory)
	first, err := s.History(f.ctx, importFamily, 0, 0, 1)
	if err != nil || len(first.Records) != 1 || !first.HasMore {
		t.Fatal("first page", first, err)
	}
	insert(importSecondDevice)
	second, err := s.History(f.ctx, importFamily, first.Next, first.Until, 1)
	if err != nil || len(second.Records) != 1 || second.HasMore || second.Records[0].ID == first.Records[0].ID {
		t.Fatal("unstable page", second, err)
	}
	third, err := s.History(f.ctx, importFamily, second.Next, 0, 10)
	if err != nil || len(third.Records) != 1 {
		t.Fatal("lost later history", third, err)
	}
	empty, err := s.History(f.ctx, importUser, 0, 0, 10)
	if err != nil || len(empty.Records) != 0 {
		t.Fatal("cross-family history", err)
	}
	var quantity int
	if err := f.db.QueryRowContext(f.ctx, `SELECT quantity FROM product_batches WHERE id=$1::uuid`, importBatch).Scan(&quantity); err != nil || quantity != 7 {
		t.Fatal("history changed inventory", quantity, err)
	}
}

type processingTransport func(*http.Request) (*http.Response, error)

func (f processingTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }
func TestPostgresAIReceiptsSuppressRepeatedPaidRequests(t *testing.T) {
	f := newImportPostgresFixture(t)
	var calls atomic.Int32
	s := processing.New(f.db, processing.AIConfig{Endpoints: []processing.AIEndpoint{{Endpoint: "http://model.local/v1", Model: "server-model", Protocol: "chat", Level: "primary"}}, Client: &http.Client{Transport: processingTransport(func(r *http.Request) (*http.Response, error) {
		calls.Add(1)
		return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(`{"choices":[{"message":{"content":"draft"}}]}`))}, nil
	})}})
	request := processing.AIRequest{ID: importPlan, System: "contract", User: "text"}
	for i := 0; i < 2; i++ {
		result, err := s.Analyze(f.ctx, importFamily, importUser, request, nil)
		if err != nil || result.Content != "draft" {
			t.Fatal("analyze", result, err)
		}
	}
	if calls.Load() != 1 {
		t.Fatal("repeated inference", calls.Load())
	}
	request.User = "different"
	if _, err := s.Analyze(f.ctx, importFamily, importUser, request, nil); !errors.Is(err, processing.ErrConflict) {
		t.Fatal("request id reused", err)
	}
	// Crash/unknown outcomes are not automatically charged again.
	f.exec(t, `UPDATE processing_ai_results SET status='running',result=NULL WHERE id=$1::uuid`, importPlan)
	request.User = "text"
	if _, err := s.Analyze(f.ctx, importFamily, importUser, request, nil); !errors.Is(err, processing.ErrOutcomeUnknown) {
		t.Fatal("unknown outcome retried", err)
	}
	if calls.Load() != 1 {
		t.Fatal("unknown outcome charged again")
	}
}
func TestPostgresHistoryCursorWaitsForEarlierCommit(t *testing.T) {
	f := newImportPostgresFixture(t)
	// The statement trigger locks before identity allocation. Verify it blocks
	// another writer even if the first transaction subsequently rolls back.
	tx, err := f.db.BeginTx(f.ctx, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	if _, err := tx.ExecContext(f.ctx, `INSERT INTO consumption_records(family_id) SELECT id FROM families WHERE false`); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(f.ctx, 100*time.Millisecond)
	defer cancel()
	_, err = f.db.ExecContext(ctx, `INSERT INTO consumption_records(family_id) SELECT id FROM families WHERE false`)
	if err == nil {
		t.Fatal("second history writer passed ordering lock")
	}
}

func TestPostgresExistingOCRAndDraftAssociationMigrateWithoutReprocessing(t *testing.T) {
	f := newImportPostgresFixture(t)
	f.exec(t, `INSERT INTO products(id,family_id,name) VALUES($1::uuid,$2::uuid,'item')`, importProduct, importFamily)
	s := processing.New(f.db, processing.AIConfig{})
	u := processing.Upload{ID: importPlan, EntityType: "intake_draft", EntityID: importCategory, MediaType: "instruction_image", Content: processingImage(t), OCRText: "原本机 OCR 文本"}
	a, err := s.Upload(f.ctx, importFamily, importUser, u)
	if err != nil || a.OCRStatus != "complete" || a.OCRText != u.OCRText {
		t.Fatalf("legacy OCR not migrated: %#v %v", a, err)
	}
	s.OCR = func(context.Context, []byte) (string, error) { t.Fatal("migration repeated OCR"); return "", nil }
	if _, err := s.RunOCR(f.ctx, importFamily, u.ID); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		if err := s.Reassign(f.ctx, importFamily, u.ID, importProduct); err != nil {
			t.Fatal(err)
		}
	}
	listed, err := s.List(f.ctx, importFamily, "product", importProduct, "")
	if err != nil || len(listed) != 1 || listed[0].OCRText != u.OCRText {
		t.Fatal("association lost OCR", listed, err)
	}
	sources, searchErr := s.SearchManual(f.ctx, importFamily, importProduct, "如何找到原本机文字？")
	if searchErr != nil || len(sources) != 1 || sources[0].AssetID != u.ID {
		t.Fatalf("manual retrieval failed: %#v %v", sources, searchErr)
	}
	old, err := s.List(f.ctx, importFamily, "intake_draft", importCategory, "")
	if err != nil || len(old) != 0 {
		t.Fatal("old association still exposed", old, err)
	}
}

func TestPostgresHouseholdSourcesAndReceiptTotals(t *testing.T) {
	f := newImportPostgresFixture(t)
	f.exec(t, `INSERT INTO products(id,family_id,name,specification) VALUES($1,$2,'厨房纸','80抽')`, importProduct, importFamily)
	s := processing.New(f.db, processing.AIConfig{})
	doc := processing.HouseholdRecord{ID: importPlan, Kind: "repair", Title: "水管维修", Provider: "李师傅"}
	for i := 0; i < 2; i++ {
		if err := s.SaveHouseholdRecord(f.ctx, importFamily, importUser, doc); err != nil {
			t.Fatal(err)
		}
	}
	docs, err := s.HouseholdSources(f.ctx, importFamily, "上次谁修的水管", "")
	if err != nil || len(docs) != 1 || docs[0].Provider != "李师傅" {
		t.Fatalf("wrong record query: %#v %v", docs, err)
	}
	if other, err := s.HouseholdSources(f.ctx, importUser, "水管", ""); err != nil || len(other) > 0 {
		t.Fatalf("household record crossed family scope: %#v %v", other, err)
	}

	product := importProduct
	var total, paid int64 = 2100, 2000
	quantity := 2
	receipt := processing.Receipt{ID: importBatch, Store: "便利店", PurchaseDate: "2026-11-30",
		Currency: "CNY", TotalMinor: &total, Lines: []processing.ReceiptLine{
			{Label: "厨纸80", ProductID: &product, NetMinor: &paid, Quantity: &quantity},
		}}
	if err := s.SaveReceipt(f.ctx, importFamily, importUser, receipt); !errors.Is(err, processing.ErrInvalid) {
		t.Fatalf("mismatched receipt total accepted: %v", err)
	}
	total = paid
	for i := 0; i < 2; i++ {
		if err := s.SaveReceipt(f.ctx, importFamily, importUser, receipt); err != nil {
			t.Fatal(err)
		}
	}
	prices, err := s.PriceHistory(f.ctx, importFamily, "厨房纸", "")
	if err != nil || len(prices) != 1 || prices[0].Label != "厨纸80" ||
		prices[0].Specification != "80抽" || *prices[0].NetMinor != 2000 {
		t.Fatalf("wrong price history: %#v %v", prices, err)
	}
	if other, err := s.PriceHistory(f.ctx, importUser, "", ""); err != nil || len(other) > 0 {
		t.Fatalf("price history crossed family scope: %#v %v", other, err)
	}
}
