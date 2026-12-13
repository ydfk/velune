package corebridge

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"sync"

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
	return config.ParseRawConfig(raw)
}
func applyCoreConfiguration(parsed *config.Config) {
	geoSettingsMutex.Lock()
	defer geoSettingsMutex.Unlock()
	executor.ApplyConfig(parsed, true)
}

// 数据库只从绑定的哈希输入复制到专属目录；不让上游以用户 URL 补下载或读旧 home。
func prepareGeoScope(content []byte, raw *config.RawConfig, directory string) (*geoScope, error) {
	names, err := geoNeededNames(content, raw)
	if err != nil {
		return nil, err
	}
	marker, err := decodeGeoManifest(content)
	if err != nil {
		return nil, err
	}
	if len(names) == 0 {
		if marker != nil {
			return nil, ErrResource
		}
		return nil, nil
	}
	if marker == nil {
		return nil, ErrGeodataRequired
	}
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
	for _, entry := range marker.Files {
		request := ResourceRequest{Filename: entry.Filename, MaximumSize: entry.ByteCount}
		data, err := readStagedResource(directory, request)
		if err != nil {
			return nil, err
		}
		digest := sha256.Sum256(data)
		if len(data) != entry.ByteCount || hex.EncodeToString(digest[:]) != entry.SHA256 {
			return nil, ErrResource
		}
		switch entry.Name {
		case "mmdb", "asn":
			if _, err := validateGeoMMDB(data, entry.Name == "asn"); err != nil {
				return nil, err
			}
			reader, err := maxminddb.FromBytes(data)
			if err != nil {
				return nil, ErrResource
			}
			if entry.Name == "mmdb" {
				ipReader = reader
			} else {
				asnReader = reader
			}
		default:
			if _, err := validateGeoAsset(entry.Name, data); err != nil {
				return nil, err
			}
		}
		if err := os.WriteFile(filepath.Join(home, geoCanonicalNames[entry.Name]), data, 0400); err != nil {
			return nil, ErrResource
		}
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
