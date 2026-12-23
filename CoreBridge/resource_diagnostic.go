package corebridge

import (
	"encoding/json"
	"strings"
	"sync"
)

// ResourceDiagnostic 记录脱敏后的最后一次资源规划/校验/编译失败摘要。
// 绝不包含订阅 URL、本机绝对路径、请求头或节点凭据。
type ResourceDiagnostic struct {
	SchemaVersion int    `json:"schemaVersion"`
	Stage         string `json:"stage"`
	Kind          string `json:"kind"`
	Name          string `json:"name"`
	Reason        string `json:"reason"`
	Actual        int    `json:"actual"`
	Limit         int    `json:"limit"`
}

var (
	lastDiagnosticMu sync.Mutex
	lastDiagnostic   *ResourceDiagnostic
)

func sanitizeDiagnosticText(input string, maxBytes int) string {
	var builder strings.Builder
	for _, r := range input {
		if r < 0x20 || r == 0x7f {
			continue
		}
		if builder.Len()+len(string(r)) > maxBytes {
			break
		}
		builder.WriteRune(r)
	}
	return builder.String()
}

func clearLastResourceDiagnostic() {
	lastDiagnosticMu.Lock()
	lastDiagnostic = nil
	lastDiagnosticMu.Unlock()
}

func setLastResourceDiagnostic(stage, kind, name, reason string, actual, limit int) {
	lastDiagnosticMu.Lock()
	lastDiagnostic = &ResourceDiagnostic{
		SchemaVersion: 1,
		Stage:         sanitizeDiagnosticText(stage, 32),
		Kind:          sanitizeDiagnosticText(kind, 16),
		Name:          sanitizeDiagnosticText(name, 128),
		Reason:        sanitizeDiagnosticText(reason, 64),
		Actual:        actual,
		Limit:         limit,
	}
	lastDiagnosticMu.Unlock()
}

// LastResourceDiagnosticJSON 返回最后一次脱敏资源诊断的 JSON 编码，无记录时返回 nil。
func LastResourceDiagnosticJSON() []byte {
	lastDiagnosticMu.Lock()
	current := lastDiagnostic
	lastDiagnosticMu.Unlock()
	if current == nil {
		return nil
	}
	encoded, err := json.Marshal(current)
	if err != nil {
		return nil
	}
	return encoded
}
