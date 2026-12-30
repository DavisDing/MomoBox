package family

// Authorize centralizes the role matrix so HTTP and future application
// adapters do not duplicate authorization rules.
type Permission string

const (
	PermissionView         Permission = "view"
	PermissionCreateInvite Permission = "create_invite"
	PermissionReviewJoin   Permission = "review_join"
	PermissionSetRole      Permission = "set_role"
	PermissionRemoveMember Permission = "remove_member"
	PermissionRenameFamily Permission = "rename_family"
)

func Authorize(role Role, permission Permission) bool {
	switch permission {
	case PermissionView:
		return CanViewFamily(role)
	case PermissionCreateInvite:
		return CanCreateInvite(role)
	case PermissionReviewJoin:
		return CanReviewJoinRequests(role)
	case PermissionSetRole:
		return role == RoleOwner
	case PermissionRemoveMember:
		return role == RoleOwner || role == RoleAdmin
	case PermissionRenameFamily:
		return CanRenameFamily(role)
	default:
		return false
	}
}

func CanReviewJoinRequests(role Role) bool {
	return role == RoleOwner || role == RoleAdmin
}

func CanSetMemberRole(actor, target, role Role) bool {
	return Authorize(actor, PermissionSetRole) &&
		(target == RoleAdmin || target == RoleMember) &&
		(role == RoleAdmin || role == RoleMember)
}

func CanRemoveMember(actor, target Role) bool {
	return (actor == RoleOwner && (target == RoleAdmin || target == RoleMember)) ||
		(actor == RoleAdmin && target == RoleMember)
}
