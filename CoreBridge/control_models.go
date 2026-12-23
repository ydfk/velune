package corebridge

const MaxControlSize = 12 * 1024

type ControlRequest struct {
	RuleScope        int    `json:"ruleScope,omitempty"`
	RuleIndex        *int   `json:"ruleIndex,omitempty"`
	RuleField        string `json:"ruleField,omitempty"`
	Command          string `json:"command"`
	LogBefore        int64  `json:"logBefore,omitempty"`
	LogLevel         string `json:"logLevel,omitempty"`
	ConnectionID     string `json:"connectionID,omitempty"`
	ConnectionCursor string `json:"connectionCursor,omitempty"`
	Group            string `json:"group,omitempty"`
	Node             string `json:"node,omitempty"`
	Mode             string `json:"mode,omitempty"`
	Query            string `json:"query,omitempty"`
	QueryRegex       bool   `json:"queryRegex,omitempty"`
	MatchTarget      string `json:"matchTarget,omitempty"`
	MatchNetwork     string `json:"matchNetwork,omitempty"`
	Offset           int    `json:"offset,omitempty"`
	Limit            int    `json:"limit,omitempty"`
	URL              string `json:"url,omitempty"`
	TimeoutMS        int    `json:"timeoutMilliseconds,omitempty"`
}

type GroupSummary struct {
	Name        string `json:"name"`
	Type        string `json:"type"`
	Selected    string `json:"selected"`
	Selectable  bool   `json:"selectable"`
	Hidden      bool   `json:"hidden"`
	MemberCount int    `json:"memberCount"`
	Icon        string `json:"icon,omitempty"`
}

type MemberSummary struct {
	Name        string `json:"name"`
	Type        string `json:"type"`
	IsGroup     bool   `json:"isGroup"`
	SupportsUDP bool   `json:"supportsUDP"`
}

type GroupPage struct {
	Items      []GroupSummary `json:"items"`
	Total      int            `json:"total"`
	NextOffset *int           `json:"nextOffset,omitempty"`
}

type MemberPage struct {
	Group      GroupSummary    `json:"group"`
	Items      []MemberSummary `json:"items"`
	Total      int             `json:"total"`
	NextOffset *int            `json:"nextOffset,omitempty"`
}

type Measurement struct {
	Node       string `json:"node"`
	DurationMS uint16 `json:"durationMilliseconds"`
}

type RuleMatchResult struct {
	Matched     bool     `json:"matched"`
	Mode        string   `json:"mode"`
	Target      string   `json:"target"`
	ScopeID     int      `json:"scopeID"`
	ScopeName   string   `json:"scopeName"`
	RuleIndex   int      `json:"ruleIndex"`
	RuleType    string   `json:"ruleType"`
	RulePayload string   `json:"rulePayload"`
	Adapter     string   `json:"adapter"`
	Chains      []string `json:"chains"`
	Note        string   `json:"note,omitempty"`
}

type ControlReply struct {
	RuleScopes         *RuleScopePage   `json:"ruleScopes,omitempty"`
	Rules              *RulePage        `json:"rules,omitempty"`
	RuleText           *RuleTextPage    `json:"ruleText,omitempty"`
	RuleMatch          *RuleMatchResult `json:"ruleMatch,omitempty"`
	Logs               *LogPage         `json:"logs,omitempty"`
	LogSettings        *LogSettings     `json:"logSettings,omitempty"`
	Connections        *ConnectionPage  `json:"connections,omitempty"`
	ClosedConnectionID string           `json:"closedConnectionID,omitempty"`
	Error              string           `json:"error,omitempty"`
	Mode               string           `json:"mode,omitempty"`
	Groups             *GroupPage       `json:"groups,omitempty"`
	Members            *MemberPage      `json:"members,omitempty"`
	Selection          *GroupSummary    `json:"selection,omitempty"`
	Measurement        *Measurement     `json:"measurement,omitempty"`
}
