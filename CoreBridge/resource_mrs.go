package corebridge

import (
	"bytes"
	"encoding/binary"
	"io"
	"net/netip"
	"strings"
	"unicode/utf8"

	"github.com/klauspost/compress/zstd"
	"github.com/metacubex/mihomo/component/trie"
	"github.com/metacubex/mihomo/rules/provider"
	"go4.org/netipx"
)

const maxMRSDecodedSize = 64 * 1024 * 1024
const maxMRSRules = 1000000
const maxMRSNodes = 8 * 1024 * 1024
const maxMRSDomainDepth = 4096

type mrsCursor struct {
	data   []byte
	offset int
}

func (c *mrsCursor) take(n int) ([]byte, error) {
	if n < 0 || n > len(c.data)-c.offset {
		return nil, ErrResource
	}
	value := c.data[c.offset : c.offset+n]
	c.offset += n
	return value, nil
}
func (c *mrsCursor) number() (uint64, error) {
	value, err := c.take(8)
	if err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint64(value), nil
}
func (c *mrsCursor) field(width int) ([]byte, error) {
	length, err := c.number()
	if err != nil || length < 1 || length > uint64((len(c.data)-c.offset)/width) {
		return nil, ErrResource
	}
	return c.take(int(length) * width)
}
func mrsBit(words []byte, index int) bool {
	word := binary.BigEndian.Uint64(words[index/64*8:])
	return word&(uint64(1)<<uint(index%64)) != 0
}
func mrsPaddingZero(words []byte, used int) bool {
	for index := used; index < len(words)*8; index++ {
		if mrsBit(words, index) {
			return false
		}
	}
	return true
}

// 先验证所有声明长度、树形和遍历预算，再调用固定上游公开策略；不让未校验长度进入分配。
func preflightMRSDomain(data []byte, declared int) error {
	c := mrsCursor{data: data}
	version, err := c.take(1)
	if err != nil || version[0] != 1 {
		return ErrResource
	}
	leaves, err := c.field(8)
	if err != nil {
		return err
	}
	bitmap, err := c.field(8)
	if err != nil {
		return err
	}
	labels, err := c.field(1)
	if err != nil {
		return err
	}
	nodes := len(labels) + 1
	if c.offset != len(data) || nodes > maxMRSNodes ||
		len(leaves) != ((nodes+63)/64)*8 || len(bitmap) != ((2*nodes-1+63)/64)*8 ||
		!mrsPaddingZero(leaves, nodes) || !mrsPaddingZero(bitmap, 2*nodes-1) || mrsBit(leaves, 0) {
		return ErrResource
	}
	depths := make([]uint16, nodes)
	position, child, terminals, textBytes := 0, 1, 0, 0
	for node := 0; node < nodes; node++ {
		if node >= child {
			return ErrResource
		}
		first := child
		previous := -1
		for position < 2*nodes-1 && !mrsBit(bitmap, position) {
			if child >= nodes || depths[node] >= maxMRSDomainDepth {
				return ErrResource
			}
			label := int(labels[child-1])
			if label == 0 || label <= previous {
				return ErrResource
			}
			previous = label
			depths[child] = depths[node] + 1
			child++
			position++
		}
		if position >= 2*nodes-1 {
			return ErrResource
		}
		position++
		terminal := mrsBit(leaves, node)
		if child == first && !terminal {
			return ErrResource
		}
		if terminal {
			terminals++
			textBytes += int(depths[node])
			if terminals > 2*declared || textBytes > 2*MaxConfigurationSize {
				return ErrConfigurationLimit
			}
		}
	}
	if child != nodes || position != 2*nodes-1 || terminals == 0 {
		return ErrResource
	}
	return nil
}
func preflightMRSIP(data []byte, declared int) error {
	c := mrsCursor{data: data}
	version, err := c.take(1)
	if err != nil || version[0] != 1 {
		return ErrResource
	}
	ranges, err := c.field(32)
	if err != nil || c.offset != len(data) || len(ranges)/32 > declared {
		return ErrResource
	}
	var previous netip.Addr
	for offset := 0; offset < len(ranges); offset += 32 {
		from := netip.AddrFrom16([16]byte(ranges[offset : offset+16])).Unmap()
		to := netip.AddrFrom16([16]byte(ranges[offset+16 : offset+32])).Unmap()
		if from.Is4() != to.Is4() || !netipx.IPRangeFrom(from, to).IsValid() ||
			(previous.IsValid() && previous.Compare(from) >= 0) {
			return ErrResource
		}
		previous = to
	}
	return nil
}

type mrsStrategy interface {
	FromMrs(io.Reader, int) error
	DumpMrs(func(string) bool)
}

func decodeAndValidateMRS(content []byte, behavior string) (mrsStrategy, int, error) {
	behavior = strings.ToLower(strings.TrimSpace(behavior))
	if behavior != "domain" && behavior != "ipcidr" {
		setLastResourceDiagnostic("mrs", "rule", "", "unsupportedMRSBehavior", 0, 0)
		return nil, 0, ErrResourceUnsupported
	}
	reader, err := zstd.NewReader(bytes.NewReader(content), zstd.WithDecoderConcurrency(1),
		zstd.WithDecoderLowmem(true), zstd.WithDecoderMaxMemory(maxMRSDecodedSize), zstd.WithDecoderMaxWindow(8*1024*1024))
	if err != nil {
		setLastResourceDiagnostic("mrs", "rule", "", "invalidMRSZstd", len(content), maxMRSDecodedSize)
		return nil, 0, ErrResource
	}
	defer reader.Close()
	decoded, err := io.ReadAll(io.LimitReader(reader, maxMRSDecodedSize+1))
	if err != nil {
		setLastResourceDiagnostic("mrs", "rule", "", "invalidMRSZstdStream", len(content), maxMRSDecodedSize)
		return nil, 0, ErrResource
	}
	if len(decoded) > maxMRSDecodedSize {
		setLastResourceDiagnostic("mrs", "rule", "", "mrsDecodedSizeExceeded", len(decoded), maxMRSDecodedSize)
		return nil, 0, ErrConfigurationLimit
	}
	c := mrsCursor{data: decoded}
	header, err := c.take(5)
	expected := byte(0)
	if behavior == "ipcidr" {
		expected = 1
	}
	if err != nil || !bytes.Equal(header[:4], []byte{'M', 'R', 'S', 1}) || header[4] != expected {
		setLastResourceDiagnostic("mrs", "rule", "", "invalidMRSHeader", len(decoded), maxMRSDecodedSize)
		return nil, 0, ErrResource
	}
	count, err := c.number()
	if err != nil || count < 1 || count > maxMRSRules {
		if count > maxMRSRules {
			setLastResourceDiagnostic("mrs", "rule", "", "mrsRuleCountExceeded", int(count), maxMRSRules)
		} else {
			setLastResourceDiagnostic("mrs", "rule", "", "invalidMRSCount", int(count), maxMRSRules)
		}
		return nil, 0, ErrResource
	}
	extra, err := c.number()
	if err != nil || extra > uint64(len(decoded)-c.offset) {
		setLastResourceDiagnostic("mrs", "rule", "", "invalidMRSExtra", len(decoded), maxMRSDecodedSize)
		return nil, 0, ErrResource
	}
	if _, err = c.take(int(extra)); err != nil {
		setLastResourceDiagnostic("mrs", "rule", "", "invalidMRSExtra", len(decoded), maxMRSDecodedSize)
		return nil, 0, ErrResource
	}
	body := decoded[c.offset:]
	var strategy mrsStrategy
	if behavior == "domain" {
		err = preflightMRSDomain(body, int(count))
		strategy = provider.NewDomainStrategy()
	} else {
		err = preflightMRSIP(body, int(count))
		strategy = provider.NewIPCidrStrategy()
	}
	if err != nil {
		return nil, 0, err
	}
	bodyReader := bytes.NewReader(body)
	if strategy.FromMrs(bodyReader, int(count)) != nil || bodyReader.Len() != 0 {
		setLastResourceDiagnostic("mrs", "rule", "", "invalidMRSBody", int(count), maxMRSRules)
		return nil, 0, ErrResource
	}
	return strategy, int(count), nil
}

// validateMRSAndCount 仅验证压缩 .mrs 文件完整性并返回规则数，避免将大型规则集展开成明文字符串数组。
func validateMRSAndCount(content []byte, behavior string) (int, error) {
	_, count, err := decodeAndValidateMRS(content, behavior)
	return count, err
}

func mrsResourcePayload(content []byte, behavior string) ([]string, error) {
	behavior = strings.ToLower(strings.TrimSpace(behavior))
	strategy, count, err := decodeAndValidateMRS(content, behavior)
	if err != nil {
		return nil, err
	}
	payload := []string{}
	total := 0
	var payloadError error
	strategy.DumpMrs(func(value string) bool {
		if value == "" || !utf8.ValidString(value) || bytes.ContainsRune([]byte(value), 0) {
			payloadError = ErrResource
			return false
		}
		if behavior == "domain" {
			if _, err := trie.ValidAndSplitDomain(value); err != nil {
				payloadError = ErrResource
				return false
			}
		} else if _, err := netip.ParsePrefix(value); err != nil {
			payloadError = ErrResource
			return false
		}
		if len(payload) >= count || len(value) > MaxConfigurationSize-total {
			setLastResourceDiagnostic("mrs", "rule", "", "mrsExpandedSizeExceeded", total+len(value), MaxConfigurationSize)
			payloadError = ErrConfigurationLimit
			return false
		}
		total += len(value)
		payload = append(payload, value)
		return true
	})
	if payloadError != nil {
		return nil, payloadError
	}
	if len(payload) == 0 {
		return nil, ErrResource
	}
	return payload, nil
}

func validateRuleResourceFormat(mapping map[string]any) error {
	format := normalizedStringField(mapping, "format")
	switch format {
	case "", "yaml", "yml", "text":
		return nil
	case "mrs":
		behavior := normalizedStringField(mapping, "behavior")
		providerType := normalizedStringField(mapping, "type")
		if providerType != "inline" && (behavior == "domain" || behavior == "ipcidr") {
			return nil
		}
	}
	return ErrResourceUnsupported
}
