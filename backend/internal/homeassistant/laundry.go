package homeassistant

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
	"unicode"
)

var programAttributePattern = regexp.MustCompile(`^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,119}$`)

func ValidateLinkageProgram(rule LinkageRule) error {
	if !validLinkageValue(rule.StartState) || !validLinkageValue(rule.CompleteState) ||
		rule.StartState == rule.CompleteState {
		return fmt.Errorf("start_state and complete_state must be distinct available HA states")
	}
	if rule.ProgramEntityID == "" {
		if rule.ProgramAttribute != "" || len(rule.ProgramRecipes) != 0 {
			return fmt.Errorf("program_entity_id is required for program recipes")
		}
		return nil
	}
	if err := validateEntityID(rule.ProgramEntityID); err != nil {
		return err
	}
	if rule.ProgramAttribute != "" && !programAttributePattern.MatchString(rule.ProgramAttribute) {
		return fmt.Errorf("program_attribute must name one HA state attribute")
	}
	if rule.ProgramEntityID == rule.EntityID && rule.ProgramAttribute == "" {
		return fmt.Errorf("program_attribute is required when using the cycle entity")
	}
	if len(rule.ProgramRecipes) == 0 || len(rule.ProgramRecipes) > 40 {
		return fmt.Errorf("configure 1 to 40 program recipes")
	}
	for program, recipe := range rule.ProgramRecipes {
		if !validLinkageValue(program) || !validateUUIDLike(recipe) {
			return fmt.Errorf("invalid program value or recipe ID")
		}
	}
	return nil
}

func validLinkageValue(value string) bool {
	switch strings.ToLower(value) {
	case "", "unknown", "unavailable":
		return false
	}
	return value == strings.TrimSpace(value) && len(value) <= 240 && strings.IndexFunc(value, unicode.IsControl) < 0
}

func programValue(state string, attributes map[string]any, attribute string) string {
	if attribute != "" {
		switch value := attributes[attribute].(type) {
		case string:
			state = value
		case float64:
			state = strconv.FormatFloat(value, 'f', -1, 64)
		default:
			return ""
		}
	}
	state = strings.TrimSpace(state)
	if !validLinkageValue(state) {
		return ""
	}
	return state
}
