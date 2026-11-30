package httpapi

import (
	"errors"
	"net/http"

	"github.com/momobox/backend/internal/processing"
)

func householdError(w http.ResponseWriter, r *http.Request, err error) {
	if errors.Is(err, processing.ErrInvalid) {
		writeError(w, r, 400, "VALIDATION_FAILED", "invalid household data or reference", nil)
	} else if errors.Is(err, processing.ErrConflict) {
		writeError(w, r, 409, "HOUSEHOLD_CONFLICT", "record ID is already in use", nil)
	} else {
		writeError(w, r, 500, "HOUSEHOLD_REQUEST_FAILED", "household data request failed", nil)
	}
}

func (h *Handler) householdRecords(w http.ResponseWriter, r *http.Request) {
	c, ok := h.processingActor(w, r)
	if !ok {
		return
	}
	switch r.Method {
	case http.MethodGet:
		q := r.URL.Query()
		out, err := h.deps.Processing.HouseholdSources(r.Context(), c.FamilyID, q.Get("q"), q.Get("id"))
		if err != nil {
			householdError(w, r, err)
			return
		}
		writeJSON(w, 200, map[string]any{"records": out})
	case http.MethodPost:
		var input processing.HouseholdRecord
		if !h.decodeJSON(w, r, &input) {
			return
		}
		if err := h.deps.Processing.SaveHouseholdRecord(r.Context(), c.FamilyID, c.UserID, input); err != nil {
			householdError(w, r, err)
			return
		}
		writeJSON(w, 200, map[string]string{"id": input.ID})
	default:
		w.Header().Set("Allow", "GET, POST")
		writeError(w, r, 405, "METHOD_NOT_ALLOWED", "method not allowed", nil)
	}
}

func (h *Handler) householdReceipts(w http.ResponseWriter, r *http.Request) {
	c, ok := h.processingActor(w, r)
	if !ok {
		return
	}
	switch r.Method {
	case http.MethodGet:
		q := r.URL.Query()
		out, err := h.deps.Processing.PriceHistory(r.Context(), c.FamilyID, q.Get("q"), q.Get("product_id"))
		if err != nil {
			householdError(w, r, err)
			return
		}
		writeJSON(w, 200, map[string]any{"prices": out})
	case http.MethodPost:
		var input processing.Receipt
		if !h.decodeJSON(w, r, &input) {
			return
		}
		if err := h.deps.Processing.SaveReceipt(r.Context(), c.FamilyID, c.UserID, input); err != nil {
			householdError(w, r, err)
			return
		}
		writeJSON(w, 200, map[string]string{"id": input.ID})
	default:
		w.Header().Set("Allow", "GET, POST")
		writeError(w, r, 405, "METHOD_NOT_ALLOWED", "method not allowed", nil)
	}
}
