BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('momobox:postgres:migrations', 0));
SET LOCAL search_path = public;

-- Index the latest change per product image, including deleted assets.
-- Backfill only metadata, without rewriting the media table or image bytes.
LOCK TABLE media_assets IN SHARE ROW EXCLUSIVE MODE;
CREATE SEQUENCE product_media_sync_cursor CACHE 1;
CREATE TABLE product_media_sync (
    family_id UUID NOT NULL,
    asset_id UUID NOT NULL,
    cursor BIGINT NOT NULL,
    PRIMARY KEY (family_id, asset_id),
    FOREIGN KEY (family_id, asset_id) REFERENCES media_assets(family_id, id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX product_media_sync_family_cursor ON product_media_sync(family_id, cursor);

INSERT INTO product_media_sync (family_id, asset_id, cursor)
SELECT family_id, id, nextval('product_media_sync_cursor')
FROM media_assets WHERE entity_type = 'product';

CREATE FUNCTION record_product_media_change() RETURNS trigger
LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF ROW(OLD.entity_type, OLD.entity_id, OLD.ocr_status, OLD.ocr_text, OLD.ocr_error, OLD.deleted_at)
           IS NOT DISTINCT FROM
           ROW(NEW.entity_type, NEW.entity_id, NEW.ocr_status, NEW.ocr_text, NEW.ocr_error, NEW.deleted_at) THEN
            RETURN NULL;
        END IF;
    END IF;

    -- Allocate in commit order within each family. A client must never
    -- advance past an earlier revision still waiting to commit.
    PERFORM pg_advisory_xact_lock(hashtextextended('momobox:product-media:' || NEW.family_id::text, 0));
    INSERT INTO product_media_sync (family_id, asset_id, cursor)
    VALUES (NEW.family_id, NEW.id, nextval('product_media_sync_cursor'))
    ON CONFLICT (family_id, asset_id) DO UPDATE SET cursor = EXCLUDED.cursor;
    RETURN NULL;
END;
$$;

CREATE TRIGGER product_media_sync_change
AFTER INSERT OR UPDATE OF entity_type, entity_id, ocr_status, ocr_text, ocr_error, deleted_at ON media_assets
FOR EACH ROW WHEN (NEW.entity_type = 'product')
EXECUTE FUNCTION record_product_media_change();

COMMIT;
