package httpapi

import (
	"context"
	"net/http"

	"github.com/momobox/backend/internal/auth"
	"github.com/momobox/backend/internal/family"
)

func (h *Handler) initializeFamily(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodPost) || !h.requireService(w, r, "family", h.deps.Family) {
		return
	}
	claims, _, ok := h.requireAuth(w, r)
	if !ok {
		return
	}
	service, ok := h.deps.Family.(interface {
		Initialize(context.Context, string) (family.FamilyResponse, error)
	})
	if !ok {
		writeError(w, r, 503, "SERVICE_UNAVAILABLE", "family initialization unavailable", nil)
		return
	}
	result, err := service.Initialize(r.Context(), claims.UserID)
	if err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, 200, result)
}

func (h *Handler) createFamily(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodPost) || !h.requireService(w, r, "family", h.deps.Family) {
		return
	}
	claims, _, ok := h.requireAuth(w, r)
	if !ok {
		return
	}
	var request family.CreateFamilyRequest
	if !h.decodeJSON(w, r, &request) {
		return
	}
	response, err := h.deps.Family.CreateFamily(r.Context(), claims.UserID, request)
	if err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, http.StatusCreated, response)
}

func (h *Handler) currentFamily(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodGet) || !h.requireService(w, r, "family", h.deps.Family) {
		return
	}
	claims, _, ok := h.requireAuth(w, r)
	if !ok {
		return
	}
	response, err := h.deps.Family.CurrentFamily(r.Context(), claims.UserID)
	if err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

func (h *Handler) createInvite(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodPost) || !h.requireService(w, r, "family", h.deps.Family) {
		return
	}
	claims, _, ok := h.requireAuth(w, r)
	if !ok {
		return
	}
	var request family.CreateInviteRequest
	if !h.decodeJSON(w, r, &request) {
		return
	}
	response, err := h.deps.Family.CreateInvite(r.Context(), claims.UserID, claims.FamilyID, request)
	if err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, http.StatusCreated, response)
}

func (h *Handler) joinFamily(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodPost) || !h.requireService(w, r, "family", h.deps.Family) {
		return
	}
	claims, _, ok := h.requireAuth(w, r)
	if !ok {
		return
	}
	var request family.JoinFamilyRequest
	if !h.decodeJSON(w, r, &request) {
		return
	}
	response, err := h.deps.Family.Join(r.Context(), claims.UserID, request)
	if err != nil {
		auditAuthFailure(r)
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

func (h *Handler) listMembers(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodGet) || !h.requireService(w, r, "family", h.deps.Family) {
		return
	}
	claims, _, ok := h.requireAuth(w, r)
	if !ok {
		return
	}
	response, err := h.deps.Family.ListMembers(r.Context(), claims.UserID, claims.FamilyID)
	if err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

// Applicants have an authenticated account but no family yet. The user ID
// always comes from the verified session, never from a query parameter.
func (h *Handler) latestJoinRequest(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodGet) || !h.requireService(w, r, "family", h.deps.Family) {
		return
	}
	claims, _, ok := h.requireAuth(w, r)
	if !ok {
		return
	}
	response, err := h.deps.Family.LatestJoinRequest(r.Context(), claims.UserID)
	if err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

func (h *Handler) familyManager(w http.ResponseWriter, r *http.Request, permission family.Permission) (auth.AccessTokenClaims, bool) {
	if !h.requireService(w, r, "family", h.deps.Family) {
		return auth.AccessTokenClaims{}, false
	}
	claims, _, ok := h.requireAuth(w, r)
	if !ok {
		return auth.AccessTokenClaims{}, false
	}
	if claims.FamilyID == "" || !family.Authorize(family.Role(claims.Role), permission) {
		writeError(w, r, http.StatusForbidden, "FORBIDDEN", "family management permission required", nil)
		return auth.AccessTokenClaims{}, false
	}
	return claims, true
}

func (h *Handler) listJoinRequests(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodGet) {
		return
	}
	claims, ok := h.familyManager(w, r, family.PermissionReviewJoin)
	if !ok {
		return
	}
	response, err := h.deps.Family.ListJoinRequests(r.Context(), claims.UserID, claims.FamilyID)
	if err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

func (h *Handler) reviewJoinRequest(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodPost) {
		return
	}
	claims, ok := h.familyManager(w, r, family.PermissionReviewJoin)
	var request family.ReviewJoinRequest
	if !ok || !h.decodeJSON(w, r, &request) {
		return
	}
	response, err := h.deps.Family.ReviewJoinRequest(r.Context(), claims.UserID, claims.FamilyID, request)
	if err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeJSON(w, http.StatusOK, response)
}

func (h *Handler) setMemberRole(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodPost) {
		return
	}
	claims, ok := h.familyManager(w, r, family.PermissionSetRole)
	var request family.SetMemberRoleRequest
	if !ok || !h.decodeJSON(w, r, &request) {
		return
	}
	if err := h.deps.Family.SetMemberRole(r.Context(), claims.UserID, claims.FamilyID, request); err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeNoContent(w)
}

func (h *Handler) removeMember(w http.ResponseWriter, r *http.Request) {
	if !h.method(w, r, http.MethodPost) {
		return
	}
	claims, ok := h.familyManager(w, r, family.PermissionRemoveMember)
	var request family.RemoveMemberRequest
	if !ok || !h.decodeJSON(w, r, &request) {
		return
	}
	if err := h.deps.Family.RemoveMember(r.Context(), claims.UserID, claims.FamilyID, request); err != nil {
		h.serviceError(w, r, err)
		return
	}
	writeNoContent(w)
}
