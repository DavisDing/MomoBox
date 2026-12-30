package homeassistant

import (
	"context"
	"log"
	"time"
)

type CatalogTarget struct {
	FamilyID, IntegrationID string
}

type CatalogTargetStore interface {
	ListCatalogTargets(context.Context) ([]CatalogTarget, error)
}

func canAutoSyncCatalog(current, next []HAEntity, plan DiscoveryDTO) bool {
	for _, change := range plan.Changes {
		if change.Action == "remove" {
			return false
		}
	}
	byAddress := make(map[string]HAEntity, len(next))
	for _, entity := range next {
		byAddress[entity.EntityID] = entity
	}
	for _, old := range current {
		replacement, ok := byAddress[old.EntityID]
		a, b := old.Source, replacement.Source
		if !ok || a.RegistryID == "" || a.RegistryID != b.RegistryID ||
			a.DeviceRegistryID != b.DeviceRegistryID || a.Platform != b.Platform ||
			a.ConfigEntry != b.ConfigEntry || old.Domain != replacement.Domain {
			return false
		}
	}
	return true
}

// RunCatalogMonitor refreshes configured NAS catalogs even when no app is open.
// It creates no grants and skips writes when the registered snapshot is unchanged.
func (s *Service) RunCatalogMonitor(ctx context.Context, store CatalogTargetStore) {
	ticker := time.NewTicker(2 * time.Minute)
	defer ticker.Stop()
	for ctx.Err() == nil {
		listCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
		targets, err := store.ListCatalogTargets(listCtx)
		cancel()
		if err == nil {
			for _, target := range targets {
				if ctx.Err() != nil {
					return
				}
				readCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
				_, _ = s.discoverCatalog(readCtx, target.FamilyID, target.IntegrationID, false, "", true)
				cancel()
			}
		} else if ctx.Err() == nil {
			log.Print("HA catalog monitor could not read enabled integrations")
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}
