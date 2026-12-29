package httpapi

import (
	"context"
	"net/http"
	"strings"
	"time"

	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/homeassistant"
	"github.com/momobox/backend/internal/processing"
)

type HAObservationService interface {
	SaveObservationRule(context.Context, string, string, homeassistant.ObservationRule) (bool, error)
	CompleteMaintenance(context.Context, string, string, homeassistant.MaintenanceRequest, string) (bool, error)
	ObservationReport(context.Context, string, string, string) (homeassistant.ObservationReport, error)
}

func (h *Handler) observationActor(w http.ResponseWriter, r *http.Request) (auth.AccessTokenClaims, bool) {
	c, ok := h.processingActor(w, r)
	if !ok {
		return c, false
	}
	if h.deps.HAEvents == nil {
		writeError(w, r, 503, "HA_EVENTS_UNAVAILABLE", "Home Assistant event history is unavailable", nil)
		return c, false
	}
	if r.Method != http.MethodGet && c.Role != "owner" && c.Role != "admin" {
		writeError(w, r, 403, "FORBIDDEN", "family administrator required", nil)
		return c, false
	}
	return c, true
}

func validObservedEntity(integrationID, entityID string) bool {
	return processing.UUID(integrationID) && len(entityID) > 0 && len(entityID) <= 255 &&
		strings.Contains(entityID, ".") && !strings.ContainsAny(entityID, " \r\n\t\x00")
}

func validObservedState(value string) bool {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", "unknown", "unavailable":
		return false
	}
	return len(value) <= 100 && !strings.ContainsAny(value, "\x00\r\n")
}

func (h *Handler) haObservations(w http.ResponseWriter, r *http.Request) {
	c, ok := h.observationActor(w, r)
	if !ok {
		return
	}
	switch r.Method {
	case http.MethodGet:
		date := r.URL.Query().Get("date")
		if date != "" {
			parsed, err := time.Parse(time.DateOnly, date)
			if err != nil || parsed.Year() < 1 || parsed.Format(time.DateOnly) != date {
				householdError(w, r, processing.ErrInvalid)
				return
			}
		}
		result, err := h.deps.HAEvents.ObservationReport(r.Context(), c.FamilyID, c.UserID, date)
		if err != nil {
			householdError(w, r, err)
			return
		}
		writeJSON(w, 200, result)
	case http.MethodPost:
		var input homeassistant.ObservationRule
		if !h.decodeJSON(w, r, &input) {
			return
		}
		input.StartState, input.EndState = strings.TrimSpace(input.StartState), strings.TrimSpace(input.EndState)
		switch input.Kind {
		case "activity":
			input.StartState, input.EndState = "off", "on"
			input.CycleLimit, input.DayLimit = 0, 0
		case "cycle":
			if !validObservedState(input.StartState) || !validObservedState(input.EndState) ||
				input.StartState == input.EndState || input.CycleLimit < 0 || input.CycleLimit > 100000 ||
				input.DayLimit < 0 || input.DayLimit > 3660 || input.CycleLimit+input.DayLimit == 0 {
				householdError(w, r, processing.ErrInvalid)
				return
			}
		case "disabled":
		default:
			householdError(w, r, processing.ErrInvalid)
			return
		}
		if !validObservedEntity(input.IntegrationID, input.EntityID) {
			householdError(w, r, processing.ErrInvalid)
			return
		}
		saved, err := h.deps.HAEvents.SaveObservationRule(r.Context(), c.FamilyID, c.UserID, input)
		if err != nil {
			householdError(w, r, err)
			return
		}
		if !saved {
			writeError(w, r, 404, "NOT_FOUND", "eligible entity not found", nil)
			return
		}
		writeJSON(w, 200, map[string]bool{"saved": true})
	default:
		w.Header().Set("Allow", "GET, POST")
		writeError(w, r, 405, "METHOD_NOT_ALLOWED", "method not allowed", nil)
	}
}

func (h *Handler) haMaintenance(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodPost) {
		return
	}
	c, ok := h.observationActor(w, r)
	if !ok {
		return
	}
	var input struct {
		homeassistant.MaintenanceRequest
		ID string `json:"id"`
	}
	if !h.decodeJSON(w, r, &input) {
		return
	}
	if !processing.UUID(input.ID) || !validObservedEntity(input.IntegrationID, input.EntityID) {
		householdError(w, r, processing.ErrInvalid)
		return
	}
	saved, err := h.deps.HAEvents.CompleteMaintenance(r.Context(), c.FamilyID, c.UserID, input.MaintenanceRequest, input.ID)
	if err != nil {
		householdError(w, r, err)
		return
	}
	if !saved {
		writeError(w, r, 404, "NOT_FOUND", "maintenance rule not found", nil)
		return
	}
	writeJSON(w, 200, map[string]bool{"saved": true})
}
