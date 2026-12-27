package corebridge

import (
	"encoding/json"
	"net"
	"runtime/metrics"
	"sort"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/gofrs/uuid/v5"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type ConnectionSummary struct {
	ID                    string   `json:"id"`
	Network               string   `json:"network"`
	Source                string   `json:"source"`
	Destination           string   `json:"destination"`
	Rule                  string   `json:"rule"`
	RulePayload           string   `json:"rulePayload"`
	Chains                []string `json:"chains"`
	StartedAtMilliseconds int64    `json:"startedAtMilliseconds"`
	Upload                int64    `json:"upload"`
	Download              int64    `json:"download"`
	Truncated             bool     `json:"truncated"`
}
type ConnectionPage struct {
	Items       []ConnectionSummary `json:"items"`
	Total       int                 `json:"total"`
	ActiveTotal int                 `json:"activeTotal"`
	NextCursor  string              `json:"nextCursor,omitempty"`
	Upload      int64               `json:"upload"`
	Download    int64               `json:"download"`
	MemoryBytes uint64              `json:"memoryBytes,omitempty"`
}

func validConnectionID(value string) bool {
	id, err := uuid.FromString(value)
	return err == nil && id.String() == value
}
func connectionText(value string, truncated *bool) string {
	clean := strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || (unicode.Is(unicode.Cf, r) && !isAllowedEmojiFormatRune(r)) || r == utf8.RuneError {
			*truncated = true
			return '\uFFFD'
		}
		return r
	}, value)
	if len(clean) <= 256 {
		return clean
	}
	*truncated = true
	end := 256
	for end > 0 && !utf8.RuneStart(clean[end]) {
		end--
	}
	return clean[:end]
}
func connectionSummary(info *statistic.TrackerInfo) ConnectionSummary {
	value := ConnectionSummary{ID: info.UUID.String(), Network: info.Metadata.NetWork.String(), Chains: []string{},
		StartedAtMilliseconds: info.Start.UnixMilli(), Upload: max(0, info.UploadTotal.Load()), Download: max(0, info.DownloadTotal.Load())}
	destination := info.Metadata.Host
	if destination == "" && info.Metadata.DstIP.IsValid() {
		destination = info.Metadata.DstIP.String()
	}
	if destination != "" {
		destination = net.JoinHostPort(destination, strconv.Itoa(int(info.Metadata.DstPort)))
	}
	if info.Metadata.SrcIP.IsValid() {
		value.Source = info.Metadata.SourceAddress()
	}
	value.Destination = connectionText(destination, &value.Truncated)
	value.Rule = connectionText(info.Rule, &value.Truncated)
	value.RulePayload = connectionText(info.RulePayload, &value.Truncated)
	for index, chain := range info.Chain {
		if index == 8 {
			value.Truncated = true
			break
		}
		value.Chains = append(value.Chains, connectionText(chain, &value.Truncated))
	}
	return value
}

// 只保留游标之后最小的一页加一个候选，不复制全部连接，也不读取进程路径或入站凭据。
func (r *Runtime) connections(request ControlRequest) ControlReply {
	page := &ConnectionPage{Items: []ConnectionSummary{}}
	candidates := []ConnectionSummary{}
	limit := controlLimit(request)
	if request.Query == "" {
		// 无搜索词快速路径（如概览页每 2 秒流量采样）：仅比较 UUID 挑出前 limit+1 条后再构造摘要字符串，
		// 避免在 50 MiB 扩展内对数百条活跃连接重复格式化与拼接字符串。
		type rankedTracker struct {
			id   string
			info *statistic.TrackerInfo
		}
		best := make([]rankedTracker, 0, limit+2)
		statistic.DefaultManager.Range(func(tracker statistic.Tracker) bool {
			page.ActiveTotal++
			info := tracker.Info()
			if info == nil || info.Metadata == nil {
				return true
			}
			page.Total++
			id := info.UUID.String()
			if id <= request.ConnectionCursor {
				return true
			}
			if len(best) == limit+1 && id >= best[limit].id {
				return true
			}
			best = append(best, rankedTracker{id: id, info: info})
			sort.Slice(best, func(i, j int) bool { return best[i].id < best[j].id })
			if len(best) > limit+1 {
				best = best[:limit+1]
			}
			return true
		})
		candidates = make([]ConnectionSummary, 0, len(best))
		for _, item := range best {
			candidates = append(candidates, connectionSummary(item.info))
		}
	} else {
		statistic.DefaultManager.Range(func(tracker statistic.Tracker) bool {
			page.ActiveTotal++
			info := tracker.Info()
			if info == nil || info.Metadata == nil {
				return true
			}
			value := connectionSummary(info)
			searchable := value.Destination + " " + value.Source + " " + value.Rule + " " + value.RulePayload + " " + strings.Join(value.Chains, " ")
			if !matchesControlQuery(searchable, request.Query) {
				return true
			}
			page.Total++
			if value.ID <= request.ConnectionCursor {
				return true
			}
			candidates = append(candidates, value)
			sort.Slice(candidates, func(i, j int) bool { return candidates[i].ID < candidates[j].ID })
			if len(candidates) > limit+1 {
				candidates = candidates[:limit+1]
			}
			return true
		})
	}
	bytesUsed := 0
	for _, value := range candidates {
		encoded, _ := json.Marshal(value)
		if len(page.Items) >= limit || bytesUsed+len(encoded) > 9000 {
			if len(page.Items) == 0 {
				return controlFailure("tooLarge")
			}
			page.NextCursor = page.Items[len(page.Items)-1].ID
			break
		}
		page.Items = append(page.Items, value)
		bytesUsed += len(encoded)
	}
	upload, download := statistic.DefaultManager.Total()
	page.Upload = max(0, upload-r.uploadBase)
	page.Download = max(0, download-r.downloadBase)
	page.MemoryBytes = currentCoreMemoryBytes()
	return ControlReply{Connections: page}
}

func currentCoreMemoryBytes() uint64 {
	samples := []metrics.Sample{{Name: "/memory/classes/heap/objects:bytes"}}
	metrics.Read(samples)
	if samples[0].Value.Kind() == metrics.KindUint64 {
		return samples[0].Value.Uint64()
	}
	return 0
}
func (r *Runtime) closeConnection(request ControlRequest) ControlReply {
	coreMu.Lock()
	if activeRuntime != r {
		coreMu.Unlock()
		return controlFailure("notRunning")
	}
	tracker := statistic.DefaultManager.Get(request.ConnectionID)
	if tracker == nil {
		coreMu.Unlock()
		return controlFailure("notFound")
	}
	select {
	case r.controlSlots <- struct{}{}:
	default:
		coreMu.Unlock()
		return controlFailure("busy")
	}
	r.controlJobs.Add(1)
	coreMu.Unlock()
	defer r.controlJobs.Done()
	defer func() { <-r.controlSlots }()
	// 持有旧会话的具体对象，在锁外关闭；不会按 ID 重新查找并误关后续会话。
	err := tracker.Close()
	if r.controlContext.Err() != nil {
		return controlFailure("notRunning")
	}
	if err != nil {
		return controlFailure("operationFailed")
	}
	return ControlReply{ClosedConnectionID: request.ConnectionID}
}
