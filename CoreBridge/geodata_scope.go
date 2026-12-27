package corebridge

import (
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/metacubex/mihomo/component/geodata"
	"github.com/metacubex/mihomo/component/mmdb"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/oschwald/maxminddb-golang"
)

var geoSettingsMutex sync.RWMutex

type geoScope struct {
	home           string
	base           string
	releaseReaders func()
}

func (s *geoScope) close() {
	if s == nil {
		return
	}
	geoSettingsMutex.Lock()
	defer geoSettingsMutex.Unlock()
	if s.home == "" {
		return
	}
	if s.releaseReaders != nil {
		s.releaseReaders()
		s.releaseReaders = nil
	}
	geodata.ClearGeoSiteCache()
	geodata.ClearGeoIPCache()
	geodata.SetGeodataMode(false)
	geodata.SetLoader("memconservative")
	geodata.SetSiteMatcher("succinct")
	geodata.SetGeoIpUrl("")
	geodata.SetMmdbUrl("")
	geodata.SetGeoSiteUrl("")
	geodata.SetASNUrl("")
	C.SetHomeDir(s.base)
	if s.home != "" {
		_ = os.RemoveAll(s.home)
		s.home = ""
	}
}
func parseCoreConfiguration(raw *config.RawConfig) (*config.Config, error) {
	geoSettingsMutex.Lock()
	defer geoSettingsMutex.Unlock()
	parsed, err := config.ParseRawConfig(raw)
	// 仅释放未编译的原始 []*router.Domain 中间切片；必须保留已编译的 SuccinctMatcherGroup 与 GeoIPMatcher 缓存，
	// 否则运行期首包与每次匹配都会从磁盘重解整份 GeoSite.dat / GeoIP.dat，引发内存暴涨与告警自毁循环。
	geodata.ClearGeoSiteRawListCache()
	return parsed, err
}
func applyCoreConfiguration(parsed *config.Config) {
	geoSettingsMutex.Lock()
	defer geoSettingsMutex.Unlock()
	executor.ApplyConfig(parsed, true)
	geodata.ClearGeoSiteRawListCache()
}

// 数据库与受控规则文件均只从绑定的哈希输入流式复制到专属临时目录；不让上游以用户 URL 补下载或读旧 home。
// skipDeepValidation 仅在 iOS 运行态启动路径使用：文件已在主 App 编译阶段完成全量校验并绑定 SHA-256，
// 扩展运行期仍强制核对流式 SHA-256，并使用 mmap 只读打开 MMDB，避免突破 50 MiB 扩展内存限制。
func prepareGeoScope(inputs geoInputs, raw *config.RawConfig, directory string, skipDeepValidation bool) (*geoScope, error) {
	return prepareGeoScopeTraced(inputs, raw, directory, skipDeepValidation, nil)
}

func prepareGeoScopeTraced(inputs geoInputs, raw *config.RawConfig, directory string, skipDeepValidation bool, trace func(string)) (*geoScope, error) {
	names, marker, err := inputs.dependencies(raw)
	if err != nil {
		return nil, err
	}
	stagedRules, err := inputs.stagedRules()
	if err != nil {
		return nil, err
	}
	hasGeo := len(names) > 0
	hasStagedRules := stagedRules != nil && len(stagedRules.Files) > 0
	if !hasGeo {
		if marker != nil {
			return nil, ErrResource
		}
		if !hasStagedRules {
			return nil, nil
		}
	}
	if hasGeo && marker == nil {
		return nil, ErrGeodataRequired
	}
	if hasGeo {
		required := map[string]bool{}
		for _, name := range names {
			required[name] = true
		}
		if len(required) != len(marker.Files) {
			return nil, ErrResource
		}
		for _, entry := range marker.Files {
			if !required[entry.Name] {
				return nil, ErrResource
			}
		}
	}
	if !filepath.IsAbs(directory) {
		return nil, ErrResource
	}
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, ErrResource
	}
	home, err := os.MkdirTemp(directory, "geo-session-")
	if err != nil {
		return nil, ErrResource
	}
	scope := &geoScope{home: home, base: directory}
	committed := false
	var ipReader, asnReader *maxminddb.Reader
	defer func() {
		if !committed {
			if ipReader != nil {
				_ = ipReader.Close()
			}
			if asnReader != nil {
				_ = asnReader.Close()
			}
			scope.close()
		}
	}()
	if hasGeo {
		for _, entry := range marker.Files {
			fileStart := time.Now()
			request := ResourceRequest{Filename: entry.Filename, MaximumSize: entry.ByteCount}
			targetPath := filepath.Join(home, geoCanonicalNames[entry.Name])
			byteCount, actualSHA, err := stageAndHashGeoFile(directory, request, targetPath)
			if err != nil {
				setLastResourceDiagnostic("stageGeo", "geodata", entry.Name, "geoFileUnavailable", byteCount, entry.ByteCount)
				return nil, err
			}
			if byteCount != entry.ByteCount || actualSHA != entry.SHA256 {
				setLastResourceDiagnostic("stageGeo", "geodata", entry.Name, "geoDigestMismatch", byteCount, entry.ByteCount)
				return nil, ErrResource
			}
			if !skipDeepValidation {
				if err := withMmapReadOnly(targetPath, entry.ByteCount, func(mapped []byte) error {
					switch entry.Name {
					case "mmdb", "asn":
						_, err := validateGeoMMDB(mapped, entry.Name == "asn")
						return err
					default:
						_, err := validateGeoAsset(entry.Name, mapped)
						return err
					}
				}); err != nil {
					setLastResourceDiagnostic("validateGeo", "geodata", entry.Name, "geoBinaryInvalid", byteCount, MaxResourceSize)
					return nil, err
				}
			}
			if entry.Name == "mmdb" || entry.Name == "asn" {
				// 使用 OS mmap 打开 MMDB，避免整份数据库切片常驻 Go 堆。
				reader, err := maxminddb.Open(targetPath)
				if err != nil {
					setLastResourceDiagnostic("stageGeo", "geodata", entry.Name, "mmdbOpenFailed", byteCount, MaxResourceSize)
					return nil, ErrResource
				}
				if entry.Name == "mmdb" {
					ipReader = reader
				} else {
					asnReader = reader
				}
			}
			emitTrace(trace, fmt.Sprintf("geo_file kind=%s bytes=%d ms=%d %s", entry.Name, byteCount, time.Since(fileStart).Milliseconds(), traceFormatHeap()))
		}
	}
	if hasStagedRules {
		stagedStart := time.Now()
		if err := prepareStagedRuleFiles(stagedRules, directory, home); err != nil {
			return nil, err
		}
		totalStagedBytes := 0
		for _, entry := range stagedRules.Files {
			totalStagedBytes += entry.ByteCount
		}
		emitTrace(trace, fmt.Sprintf("geo_staged_rules count=%d bytes=%d ms=%d %s", len(stagedRules.Files), totalStagedBytes, time.Since(stagedStart).Milliseconds(), traceFormatHeap()))
	}
	geoSettingsMutex.Lock()
	C.SetHomeDir(home)
	geodata.ClearGeoSiteCache()
	geodata.ClearGeoIPCache()
	if ipReader != nil || asnReader != nil {
		scope.releaseReaders, err = mmdb.BindReaders(ipReader, asnReader)
	}
	geoSettingsMutex.Unlock()
	if err != nil {
		return nil, ErrResource
	}
	// 旧工作排空后才调用 close；释放函数是读取器的唯一长期所有者。
	raw.GeodataLoader = "memconservative"
	raw.GeoXUrl = config.RawGeoXUrl{}
	raw.GeoAutoUpdate = false
	committed = true
	return scope, nil
}
