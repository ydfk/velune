package corebridge

type RuleScopeSummary struct {
	ID        int    `json:"id"`
	Name      string `json:"name"`
	RuleCount int    `json:"ruleCount"`
	Truncated bool   `json:"truncated"`
}
type RuleScopePage struct {
	Items      []RuleScopeSummary `json:"items"`
	Total      int                `json:"total"`
	ScopeTotal int                `json:"scopeTotal"`
	NextOffset *int               `json:"nextOffset,omitempty"`
}
type RuleSummary struct {
	Index      int     `json:"index"`
	Type       string  `json:"type"`
	Payload    string  `json:"payload"`
	Target     string  `json:"target"`
	Truncated  bool    `json:"truncated"`
	SubScopeID *int    `json:"subScopeID,omitempty"`
	Disabled   *bool   `json:"disabled,omitempty"`
	HitCount   *uint64 `json:"hitCount,omitempty"`
}
type RulePage struct {
	Scope      RuleScopeSummary `json:"scope"`
	Items      []RuleSummary    `json:"items"`
	Total      int              `json:"total"`
	Mode       string           `json:"mode"`
	NextOffset *int             `json:"nextOffset,omitempty"`
}
type RuleTextPage struct {
	ScopeID    int    `json:"scopeID"`
	RuleIndex  *int   `json:"ruleIndex,omitempty"`
	Field      string `json:"field"`
	Offset     int    `json:"offset"`
	TotalBytes int    `json:"totalBytes"`
	Text       string `json:"text"`
	NextOffset *int   `json:"nextOffset,omitempty"`
}
