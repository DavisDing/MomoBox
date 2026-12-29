package platform

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

var (
	ErrNoMigrations              = errors.New("no SQL migrations found")
	ErrInvalidMigrationFilename  = errors.New("invalid SQL migration filename")
	ErrDuplicateMigrationVersion = errors.New("duplicate SQL migration version")
	ErrUnknownAppliedMigration   = errors.New("database contains an unknown applied migration")
	ErrMigrationNameMismatch     = errors.New("applied migration name does not match the file")
	ErrMigrationChecksumMismatch = errors.New("applied migration checksum does not match the file")
	ErrUntrackedDatabase         = errors.New("database has objects but no migration records; refusing automatic initialization")
	ErrMigrationHistoryGap       = errors.New("database migration history has a gap; refusing automatic migration")
)

const migrationAdvisoryLockSQL = `SELECT pg_advisory_xact_lock(hashtextextended('momobox:postgres:migrations', 0))`

// MigrationRunner executes versioned SQL files.
type MigrationRunner interface{ Run(context.Context) error }

// MigrationRecord is the immutable identity recorded for an applied migration.
// The checksum is the sha256 digest of the exact migration file bytes, prefixed
// with "sha256:".
type MigrationRecord struct {
	Version  int64
	Name     string
	Checksum string
}

// MigrationDatabase and MigrationTransaction are deliberately small seams for
// the migration runner. Production uses the database/sql adapter below; tests
// can use an in-memory implementation without adding a third-party SQL mock.
type MigrationDatabase interface {
	DB
	StartupLedger(context.Context) ([]MigrationRecord, error)
	BeginMigration(context.Context) (MigrationTransaction, error)
}

type MigrationTransaction interface {
	AdvisoryLock(context.Context) error
	EnsureSchemaMigrations(context.Context) error
	AppliedMigrations(context.Context) ([]MigrationRecord, error)
	ExecuteMigration(context.Context, string) error
	InsertMigration(context.Context, MigrationRecord) error
	Commit() error
	Rollback() error
}

type SQLMigrationRunner struct {
	DatabaseURL string
	Directory   string
	Open        func(string) (DB, error)
	// Automatic startup must not adopt an existing database whose ledger was
	// lost. The check runs under the same transaction lock as the migration.
	RequireEmptyBootstrap bool
}

type migrationFile struct {
	version  int64
	name     string
	contents string
	checksum string
}

var migrationFilenamePattern = regexp.MustCompile(`^(\d+)_([A-Za-z0-9][A-Za-z0-9._-]*)\.sql$`)

const sqlSpaceAndComments = `\s*(?:(?:--[^\n]*(?:\n|$)|/\*.*?\*/)\s*)*`

var leadingBeginPattern = regexp.MustCompile(`(?is)^` + sqlSpaceAndComments + `BEGIN\s*;`)
var trailingCommitPattern = regexp.MustCompile(`(?is);` + sqlSpaceAndComments + `COMMIT\s*;` + sqlSpaceAndComments + `$`)

func (r SQLMigrationRunner) Run(ctx context.Context) error {
	if strings.TrimSpace(r.DatabaseURL) == "" {
		return errors.New("database URL is empty")
	}

	migrations, err := loadMigrationFiles(r.Directory)
	if err != nil {
		return err
	}

	open := r.Open
	if open == nil {
		open = OpenPostgresDefault
	}
	db, err := open(r.DatabaseURL)
	if err != nil {
		return err
	}
	defer db.Close()
	if err := db.PingContext(ctx); err != nil {
		return fmt.Errorf("ping postgres: %w", err)
	}

	migrationDB, ok := db.(MigrationDatabase)
	if !ok {
		migrationDB, ok = newSQLMigrationDatabase(db)
		if !ok {
			return errors.New("migration runner requires a database/sql-backed DB")
		}
	}

	known := make(map[int64]migrationFile, len(migrations))
	for _, migration := range migrations {
		known[migration.version] = migration
	}

	// A restart or an application-only release needs no migration transaction.
	// A pending version is always rechecked under the existing advisory lock.
	if r.RequireEmptyBootstrap {
		records, err := migrationDB.StartupLedger(ctx)
		if err != nil {
			return fmt.Errorf("read startup migration ledger: %w", err)
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if _, err := validateMigrationHistory(records, known, true); err != nil {
			return err
		}
		migrations = migrations[len(records):]
	}
	for _, migration := range migrations {
		if err := applyMigration(ctx, migrationDB, migration, known, r.RequireEmptyBootstrap); err != nil {
			return fmt.Errorf("migration %s: %w", migration.name, err)
		}
	}
	return nil
}

func loadMigrationFiles(directory string) ([]migrationFile, error) {
	if strings.TrimSpace(directory) == "" {
		directory = "./migrations"
	}
	entries, err := os.ReadDir(directory)
	if err != nil {
		return nil, fmt.Errorf("read migrations directory: %w", err)
	}

	migrations := make([]migrationFile, 0, len(entries))
	seenVersions := make(map[int64]string)
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		if !strings.HasSuffix(entry.Name(), ".sql") {
			continue
		}
		matches := migrationFilenamePattern.FindStringSubmatch(entry.Name())
		if matches == nil {
			return nil, fmt.Errorf("%w: %s", ErrInvalidMigrationFilename, entry.Name())
		}
		version, err := strconv.ParseInt(matches[1], 10, 64)
		if err != nil || version <= 0 {
			return nil, fmt.Errorf("%w: %s", ErrInvalidMigrationFilename, entry.Name())
		}
		if previous, exists := seenVersions[version]; exists {
			return nil, fmt.Errorf("%w: version %d is used by %s and %s", ErrDuplicateMigrationVersion, version, previous, entry.Name())
		}

		path := filepath.Join(directory, entry.Name())
		contents, err := os.ReadFile(path)
		if err != nil {
			return nil, fmt.Errorf("read migration %s: %w", entry.Name(), err)
		}
		migration := migrationFile{
			version:  version,
			name:     entry.Name(),
			contents: string(contents),
			checksum: checksumMigration(contents),
		}
		seenVersions[version] = entry.Name()
		migrations = append(migrations, migration)
	}
	if len(migrations) == 0 {
		return nil, ErrNoMigrations
	}
	sort.Slice(migrations, func(i, j int) bool { return migrations[i].version < migrations[j].version })
	return migrations, nil
}

func applyMigration(ctx context.Context, db MigrationDatabase, migration migrationFile, known map[int64]migrationFile, requireEmptyBootstrap bool) error {
	tx, err := db.BeginMigration(ctx)
	if err != nil {
		return fmt.Errorf("begin transaction: %w", err)
	}
	defer func() { _ = tx.Rollback() }()

	if err := tx.AdvisoryLock(ctx); err != nil {
		return fmt.Errorf("acquire advisory lock: %w", err)
	}
	if requireEmptyBootstrap {
		checker, ok := tx.(interface{ CheckBootstrap(context.Context) error })
		if !ok {
			return errors.New("automatic initialization requires a bootstrap checker")
		}
		if err := checker.CheckBootstrap(ctx); err != nil {
			return err
		}
	}
	if err := tx.EnsureSchemaMigrations(ctx); err != nil {
		return fmt.Errorf("ensure schema_migrations: %w", err)
	}

	applied, err := tx.AppliedMigrations(ctx)
	if err != nil {
		return fmt.Errorf("read schema_migrations: %w", err)
	}
	appliedByVersion, err := validateMigrationHistory(applied, known, requireEmptyBootstrap)
	if err != nil {
		return err
	}
	if _, exists := appliedByVersion[migration.version]; exists {
		return commitMigration(tx)
	}
	if requireEmptyBootstrap {
		// History may have changed since the read-only preflight. Never
		// install a later version if a prerequisite has disappeared.
		for version := range known {
			if version < migration.version && !appliedByVersion[version] {
				return ErrMigrationHistoryGap
			}
		}
	}

	if err := tx.ExecuteMigration(ctx, stripOuterTransaction(migration.contents)); err != nil {
		return fmt.Errorf("execute SQL: %w", err)
	}

	if err := tx.InsertMigration(ctx, MigrationRecord{Version: migration.version, Name: migration.name, Checksum: migration.checksum}); err != nil {
		return fmt.Errorf("record migration: %w", err)
	}

	return commitMigration(tx)
}

// A valid automatic history is exactly a prefix of the sorted image manifest.
func validateMigrationHistory(records []MigrationRecord, known map[int64]migrationFile, requirePrefix bool) (map[int64]bool, error) {
	seen := make(map[int64]bool, len(records))
	var latest int64
	for _, record := range records {
		if seen[record.Version] {
			return nil, fmt.Errorf("%w: recorded version %d", ErrDuplicateMigrationVersion, record.Version)
		}
		file, ok := known[record.Version]
		if !ok {
			return nil, fmt.Errorf("%w: version %d", ErrUnknownAppliedMigration, record.Version)
		}
		if err := validateMigrationRecord(record, file); err != nil {
			return nil, err
		}
		seen[record.Version] = true
		latest = max(latest, record.Version)
	}
	if requirePrefix {
		for version := range known {
			if version < latest && !seen[version] {
				return nil, ErrMigrationHistoryGap
			}
		}
	}
	return seen, nil
}

func validateMigrationRecord(record MigrationRecord, migration migrationFile) error {
	if record.Name != migration.name {
		return fmt.Errorf("%w: version %d is recorded as %q, file is %q", ErrMigrationNameMismatch, record.Version, record.Name, migration.name)
	}
	if record.Checksum == migration.checksum {
		return nil
	}
	return fmt.Errorf("%w: version %d (%s), recorded %q, expected %q", ErrMigrationChecksumMismatch, record.Version, record.Name, record.Checksum, migration.checksum)
}

func commitMigration(tx MigrationTransaction) error {
	if err := tx.Commit(); err != nil {
		return fmt.Errorf("commit transaction: %w", err)
	}
	return nil
}

func checksumMigration(contents []byte) string {
	digest := sha256.Sum256(contents)
	return "sha256:" + hex.EncodeToString(digest[:])
}

// stripOuterTransaction lets the runner own the transaction. Existing SQL
// files contain BEGIN/COMMIT for safe direct psql bootstrap; nested transaction
// commands are not valid when the runner executes the file in *sql.Tx.
func stripOuterTransaction(contents string) string {
	contents = leadingBeginPattern.ReplaceAllString(contents, "")
	contents = trailingCommitPattern.ReplaceAllString(contents, ";")
	return strings.TrimSpace(contents)
}

// sqlMigrationDatabase adapts the project's database/sql PostgreSQL connection
// to the narrow migration seam above.
type sqlMigrationDatabase struct{ db *sql.DB }

type sqlMigrationTransaction struct{ tx *sql.Tx }

func newSQLMigrationDatabase(db DB) (MigrationDatabase, bool) {
	switch value := db.(type) {
	case SQLDB:
		if value.DB == nil {
			return nil, false
		}
		return sqlMigrationDatabase{db: value.DB}, true
	case *SQLDB:
		if value == nil || value.DB == nil {
			return nil, false
		}
		return sqlMigrationDatabase{db: value.DB}, true
	default:
		return nil, false
	}
}

func (d sqlMigrationDatabase) PingContext(ctx context.Context) error { return d.db.PingContext(ctx) }
func (d sqlMigrationDatabase) Close() error                          { return d.db.Close() }
func (d sqlMigrationDatabase) StartupLedger(ctx context.Context) ([]MigrationRecord, error) {
	return readMigrationSchema(ctx, d.db, true)
}

func (d sqlMigrationDatabase) BeginMigration(ctx context.Context) (MigrationTransaction, error) {
	tx, err := d.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	return sqlMigrationTransaction{tx: tx}, nil
}

func (tx sqlMigrationTransaction) AdvisoryLock(ctx context.Context) error {
	_, err := tx.tx.ExecContext(ctx, migrationAdvisoryLockSQL)
	return err
}

func (tx sqlMigrationTransaction) EnsureSchemaMigrations(ctx context.Context) error {
	_, err := tx.tx.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (
		version BIGINT PRIMARY KEY,
		name TEXT NOT NULL,
		checksum TEXT NOT NULL,
		applied_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
	)`)
	return err
}

func (tx sqlMigrationTransaction) AppliedMigrations(ctx context.Context) ([]MigrationRecord, error) {
	rows, err := tx.tx.QueryContext(ctx, `SELECT version, name, checksum FROM schema_migrations ORDER BY version`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var records []MigrationRecord
	for rows.Next() {
		var record MigrationRecord
		if err := rows.Scan(&record.Version, &record.Name, &record.Checksum); err != nil {
			return nil, err
		}
		records = append(records, record)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return records, nil
}

func (tx sqlMigrationTransaction) ExecuteMigration(ctx context.Context, contents string) error {
	_, err := tx.tx.ExecContext(ctx, contents)
	return err
}

func (tx sqlMigrationTransaction) InsertMigration(ctx context.Context, record MigrationRecord) error {
	_, err := tx.tx.ExecContext(ctx, `INSERT INTO schema_migrations (version, name, checksum) VALUES ($1, $2, $3)`, record.Version, record.Name, record.Checksum)
	return err
}

func (tx sqlMigrationTransaction) Commit() error   { return tx.tx.Commit() }
func (tx sqlMigrationTransaction) Rollback() error { return tx.tx.Rollback() }
