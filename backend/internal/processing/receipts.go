package processing

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
)

type ReceiptLine struct {
	Label         string  `json:"label"`
	ProductID     *string `json:"product_id"`
	Specification string  `json:"specification"`
	Quantity      *int    `json:"quantity"`
	NetMinor      *int64  `json:"net_minor"`
	DiscountMinor int64   `json:"discount_minor"`
}

type Receipt struct {
	ID           string        `json:"id"`
	Store        string        `json:"store"`
	PurchaseDate string        `json:"purchase_date"`
	Currency     string        `json:"currency"`
	TotalMinor   *int64        `json:"total_minor"`
	Lines        []ReceiptLine `json:"lines"`
}

type PriceEntry struct {
	ReceiptLine
	Store        string `json:"store"`
	PurchaseDate string `json:"purchase_date"`
	Currency     string `json:"currency"`
	ProductName  string `json:"product_name"`
}

func (v Receipt) valid() bool {
	if !UUID(v.ID) || !validText(v.Store, 1, 255) || !validDay(&v.PurchaseDate) ||
		!currencyCode.MatchString(v.Currency) || v.TotalMinor == nil || *v.TotalMinor < 0 || *v.TotalMinor > maxAmountMinor ||
		len(v.Lines) == 0 || len(v.Lines) > 30 {
		return false
	}
	var total int64
	for _, line := range v.Lines {
		if !validText(line.Label, 1, 255) || !validText(line.Specification, 0, 255) ||
			(line.ProductID != nil && !UUID(*line.ProductID)) ||
			(line.Quantity != nil && (*line.Quantity < 1 || *line.Quantity > 9999)) ||
			line.NetMinor == nil || *line.NetMinor < 0 || *line.NetMinor > maxAmountMinor ||
			line.DiscountMinor < 0 || line.DiscountMinor > maxAmountMinor {
			return false
		}
		total += *line.NetMinor
	}
	return total == *v.TotalMinor
}

func (s *Service) SaveReceipt(ctx context.Context, family, user string, v Receipt) error {
	v.Store = strings.TrimSpace(v.Store)
	for i := range v.Lines {
		v.Lines[i].Label = strings.TrimSpace(v.Lines[i].Label)
		v.Lines[i].Specification = strings.TrimSpace(v.Lines[i].Specification)
	}
	if !v.valid() {
		return ErrInvalid
	}
	payload, err := json.Marshal(v)
	if err != nil {
		return err
	}
	digest := sha256.Sum256(payload)
	hash := hex.EncodeToString(digest[:])
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var id string
	err = tx.QueryRowContext(ctx, `INSERT INTO purchase_receipts
(family_id,id,store,purchase_date,currency,total_minor,input_hash,created_by)
VALUES($1,$2,$3,$4,$5,$6,$7,$8) ON CONFLICT(family_id,id) DO NOTHING RETURNING id::text`,
		family, v.ID, v.Store, v.PurchaseDate, v.Currency, v.TotalMinor, hash, user).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		var matches bool
		if err = tx.QueryRowContext(ctx, `SELECT input_hash=$3 AND created_by=$4::uuid
FROM purchase_receipts WHERE family_id=$1 AND id=$2`, family, v.ID, hash, user).Scan(&matches); err != nil {
			return err
		}
		if !matches {
			return ErrConflict
		}
		return nil
	}
	if err != nil {
		return err
	}
	for index, line := range v.Lines {
		name := line.Label
		if line.ProductID != nil {
			var currentSpecification string
			err = tx.QueryRowContext(ctx, `SELECT name,COALESCE(specification,'')
FROM products WHERE family_id=$1 AND id=$2 AND deleted_at IS NULL FOR SHARE`,
				family, *line.ProductID).Scan(&name, &currentSpecification)
			if errors.Is(err, sql.ErrNoRows) {
				return ErrInvalid
			}
			if err != nil {
				return err
			}
			if line.Specification == "" {
				line.Specification = currentSpecification
			}
		}
		_, err = tx.ExecContext(ctx, `INSERT INTO purchase_receipt_lines
(family_id,receipt_id,position,label,product_id,product_name,specification,quantity,net_minor,discount_minor)
VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)`, family, v.ID, index+1,
			line.Label, line.ProductID, name, line.Specification, line.Quantity, line.NetMinor, line.DiscountMinor)
		if err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *Service) PriceHistory(ctx context.Context, family, query, productID string) ([]PriceEntry, error) {
	query = strings.TrimSpace(query)
	if !validText(query, 0, 255) || (productID != "" && !UUID(productID)) {
		return nil, ErrInvalid
	}
	rows, err := s.DB.QueryContext(ctx, `SELECT l.label,l.product_id::text,l.product_name,
l.specification,l.quantity,l.net_minor,l.discount_minor,r.store,r.purchase_date::text,r.currency
FROM purchase_receipt_lines l JOIN purchase_receipts r ON r.family_id=l.family_id AND r.id=l.receipt_id
LEFT JOIN products p ON p.family_id=l.family_id AND p.id=l.product_id AND p.deleted_at IS NULL
WHERE l.family_id=$1::uuid AND ($3='' OR l.product_id=NULLIF($3,'')::uuid)
  AND ($2='' OR strpos(lower(l.label||' '||l.product_name||' '||l.specification||' '||r.store||' '||coalesce(p.name,'')),lower($2))>0)
ORDER BY r.purchase_date DESC,r.created_at DESC,r.id,l.position LIMIT 100`,
		family, query, productID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]PriceEntry, 0)
	for rows.Next() {
		var line PriceEntry
		if err := rows.Scan(&line.Label, &line.ProductID, &line.ProductName, &line.Specification,
			&line.Quantity, &line.NetMinor, &line.DiscountMinor, &line.Store, &line.PurchaseDate, &line.Currency); err != nil {
			return nil, err
		}
		out = append(out, line)
	}
	return out, rows.Err()
}
