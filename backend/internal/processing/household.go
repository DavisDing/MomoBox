package processing

import (
	"context"
	"database/sql"
	"errors"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"
)

type HouseholdRecord struct {
	ID            string  `json:"id"`
	Kind          string  `json:"kind"`
	Title         string  `json:"title"`
	Body          string  `json:"body"`
	ServiceDate   *string `json:"service_date"`
	WarrantyUntil *string `json:"warranty_until"`
	Provider      string  `json:"provider"`
	CostMinor     *int64  `json:"cost_minor"`
	Currency      string  `json:"currency"`
	AssetID       *string `json:"asset_id"`
}

type HouseholdSource struct {
	HouseholdRecord
	Snippet string `json:"snippet,omitempty"`
}

var currencyCode = regexp.MustCompile(`^[A-Z]{3}$`)

const maxAmountMinor = 999999999

func validText(value string, minimum, maximum int) bool {
	length := utf8.RuneCountInString(value)
	return length >= minimum && length <= maximum && !strings.ContainsRune(value, 0)
}

func validDay(value *string) bool {
	if value == nil {
		return true
	}
	date, err := time.Parse(time.DateOnly, *value)
	return err == nil && date.Year() >= 1 && date.Format(time.DateOnly) == *value
}

func (v HouseholdRecord) valid() bool {
	switch v.Kind {
	case "manual", "warranty", "repair", "rule":
	default:
		return false
	}
	return UUID(v.ID) && validText(v.Title, 1, 255) && validText(v.Body, 0, 24000) &&
		validText(v.Provider, 0, 255) && validDay(v.ServiceDate) && validDay(v.WarrantyUntil) &&
		(v.AssetID == nil || UUID(*v.AssetID)) &&
		(v.CostMinor == nil && v.Currency == "" ||
			v.CostMinor != nil && *v.CostMinor >= 0 && *v.CostMinor <= maxAmountMinor && currencyCode.MatchString(v.Currency))
}

func (s *Service) SaveHouseholdRecord(ctx context.Context, family, user string, v HouseholdRecord) error {
	v.Title, v.Body, v.Provider = strings.TrimSpace(v.Title), strings.TrimSpace(v.Body), strings.TrimSpace(v.Provider)
	v.ID = strings.ToLower(v.ID)
	if v.AssetID != nil {
		id := strings.ToLower(*v.AssetID)
		v.AssetID = &id
	}
	if !v.valid() {
		return ErrInvalid
	}
	tx, err := s.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if v.AssetID != nil {
		var assetID string
		err = tx.QueryRowContext(ctx, `UPDATE media_assets SET entity_type='household_record',
entity_id=$3::uuid,updated_at=CURRENT_TIMESTAMP
WHERE family_id=$1::uuid AND id=$2::uuid AND created_by=$4::uuid AND deleted_at IS NULL
  AND entity_id=$3::uuid AND entity_type IN ('intake_draft','household_record')
RETURNING id::text`, family, *v.AssetID, v.ID, user).Scan(&assetID)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrInvalid
		}
		if err != nil {
			return err
		}
	}
	var storedID string
	err = tx.QueryRowContext(ctx, `INSERT INTO household_records AS r
(family_id,id,kind,title,body,service_date,warranty_until,provider,cost_minor,currency,asset_id,created_by)
VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,NULLIF($10,''),$11,$12)
ON CONFLICT(family_id,id) DO UPDATE SET title=EXCLUDED.title
WHERE ROW(r.kind,r.title,r.body,r.service_date,r.warranty_until,r.provider,r.cost_minor,r.currency,r.asset_id,r.created_by)
  IS NOT DISTINCT FROM ROW(EXCLUDED.kind,EXCLUDED.title,EXCLUDED.body,EXCLUDED.service_date,EXCLUDED.warranty_until,
                        EXCLUDED.provider,EXCLUDED.cost_minor,EXCLUDED.currency,EXCLUDED.asset_id,EXCLUDED.created_by)
RETURNING id::text`, family, v.ID, v.Kind, v.Title, v.Body, v.ServiceDate, v.WarrantyUntil,
		v.Provider, v.CostMinor, v.Currency, v.AssetID, user).Scan(&storedID)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrConflict
	}
	if err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Service) HouseholdSources(ctx context.Context, family, query, id string) ([]HouseholdSource, error) {
	query = strings.TrimSpace(query)
	if !validText(query, 0, 500) || id != "" && !UUID(id) {
		return nil, ErrInvalid
	}
	rows, err := s.DB.QueryContext(ctx, `
WITH sources AS (
  SELECT r.id,r.kind,r.title,r.body,r.service_date,r.warranty_until,r.provider,r.cost_minor,
         COALESCE(r.currency,'') AS currency,a.id AS asset_id,COALESCE(a.ocr_text,'') AS ocr,r.created_at
  FROM household_records r
  LEFT JOIN media_assets a ON a.family_id=r.family_id AND a.id=r.asset_id AND a.deleted_at IS NULL
  WHERE r.family_id=$1::uuid AND ($3='' OR r.id=NULLIF($3,'')::uuid)
  UNION ALL
  SELECT a.id,'manual',p.name,'',NULL,NULL,'',NULL,'',a.id,a.ocr_text,a.created_at
  FROM media_assets a JOIN products p ON p.family_id=a.family_id AND p.id=a.entity_id AND p.deleted_at IS NULL
  WHERE a.family_id=$1::uuid AND a.entity_type='product' AND a.media_type='instruction_image'
    AND a.deleted_at IS NULL AND a.ocr_status='complete' AND ($3='' OR a.id=NULLIF($3,'')::uuid)
)
SELECT s.id::text,s.kind,s.title,CASE WHEN $3='' THEN substring(s.body FROM greatest(1,coalesce(hit.body_first-120,1)) FOR 900) ELSE s.body END,
       s.service_date::text,s.warranty_until::text,s.provider,s.cost_minor,s.currency,s.asset_id::text,
       substring(s.ocr FROM greatest(1,coalesce(hit.first-120,1)) FOR 900)
FROM sources s
CROSS JOIN LATERAL (
  SELECT count(*) FILTER (WHERE strpos(lower(s.title || ' ' || s.provider), t)>0)*4 +
         count(*) FILTER (WHERE strpos(lower(s.body || ' ' || s.ocr), t)>0) AS score,
         min(NULLIF(strpos(lower(s.ocr),t),0)) AS first,
         min(NULLIF(strpos(lower(s.body),t),0)) AS body_first
  FROM unnest($2::text[]) AS t WHERE t<>''
) hit
WHERE $4='' OR hit.score>0
ORDER BY hit.score DESC,s.service_date DESC NULLS LAST,s.created_at DESC,s.id
LIMIT CASE WHEN $4='' THEN 50 ELSE 8 END`, family, manualTokens(query), id, query)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]HouseholdSource, 0)
	for rows.Next() {
		var row HouseholdSource
		if err := rows.Scan(&row.ID, &row.Kind, &row.Title, &row.Body, &row.ServiceDate, &row.WarrantyUntil,
			&row.Provider, &row.CostMinor, &row.Currency, &row.AssetID, &row.Snippet); err != nil {
			return nil, err
		}
		out = append(out, row)
	}
	return out, rows.Err()
}
