package corebridge

import (
	"bytes"
	"regexp"
	"strings"
	"unicode/utf8"

	"google.golang.org/protobuf/encoding/protowire"
)

const maxGeoProtoFields = 16 * 1024 * 1024
const maxGeoRecords = 4 * 1024 * 1024

type geoProtoField struct {
	number protowire.Number
	kind   protowire.Type
	bytes  []byte
	value  uint64
}

// 只沿固定的已知消息层级下降，未知 group 不进入递归，也不按声明长度分配。
func visitGeoProto(data []byte, budget *int, visit func(geoProtoField) error) error {
	for len(data) > 0 {
		*budget--
		if *budget < 0 {
			return ErrConfigurationLimit
		}
		number, kind, n := protowire.ConsumeTag(data)
		if n < 0 || number < 1 || number > protowire.MaxValidNumber {
			return ErrResource
		}
		data = data[n:]
		field := geoProtoField{number: number, kind: kind}
		switch kind {
		case protowire.VarintType:
			field.value, n = protowire.ConsumeVarint(data)
		case protowire.BytesType:
			field.bytes, n = protowire.ConsumeBytes(data)
		case protowire.Fixed32Type:
			_, n = protowire.ConsumeFixed32(data)
		case protowire.Fixed64Type:
			_, n = protowire.ConsumeFixed64(data)
		default:
			return ErrResource
		}
		if n < 0 {
			return ErrResource
		}
		data = data[n:]
		if err := visit(field); err != nil {
			return err
		}
	}
	return nil
}
func validGeoText(value []byte, maximum int) bool {
	return len(value) <= maximum && utf8.Valid(value) && !bytes.ContainsRune(value, 0)
}

type geoProtoBudget struct {
	fields     int
	records    int
	regexBytes int
	regexCount int
}

func (b *geoProtoBudget) record() error {
	b.records++
	if b.records > maxGeoRecords {
		return ErrConfigurationLimit
	}
	return nil
}
func (b *geoProtoBudget) attribute(data []byte) error {
	return visitGeoProto(data, &b.fields, func(f geoProtoField) error {
		switch f.number {
		case 1:
			if f.kind != protowire.BytesType || !validGeoText(f.bytes, 256) {
				return ErrResource
			}
		case 2, 3:
			if f.kind != protowire.VarintType {
				return ErrResource
			}
		}
		return nil
	})
}
func (b *geoProtoBudget) domain(data []byte) error {
	if err := b.record(); err != nil {
		return err
	}
	var kind uint64
	var value []byte
	err := visitGeoProto(data, &b.fields, func(f geoProtoField) error {
		switch f.number {
		case 1:
			if f.kind != protowire.VarintType || f.value > 3 {
				return ErrResource
			}
			kind = f.value
		case 2:
			if f.kind != protowire.BytesType || !validGeoText(f.bytes, 4096) {
				return ErrResource
			}
			value = f.bytes
		case 3:
			if f.kind != protowire.BytesType {
				return ErrResource
			}
			return b.attribute(f.bytes)
		}
		return nil
	})
	if err != nil {
		return err
	}
	if kind == 1 {
		b.regexBytes += len(value)
		b.regexCount++
		if b.regexBytes > 2*1024*1024 || b.regexCount > 16384 {
			return ErrConfigurationLimit
		}
		if _, err := regexp.Compile(string(value)); err != nil {
			return ErrResource
		}
	}
	if (kind == 2 || kind == 3) && len(value) == 0 {
		return ErrResource
	}
	return nil
}
func (b *geoProtoBudget) cidr(data []byte) error {
	if err := b.record(); err != nil {
		return err
	}
	var ip []byte
	var prefix uint64
	err := visitGeoProto(data, &b.fields, func(f geoProtoField) error {
		switch f.number {
		case 1:
			if f.kind != protowire.BytesType {
				return ErrResource
			}
			ip = f.bytes
		case 2:
			if f.kind != protowire.VarintType {
				return ErrResource
			}
			prefix = f.value
		}
		return nil
	})
	if err != nil {
		return err
	}
	if (len(ip) != 4 && len(ip) != 16) || prefix > uint64(len(ip)*8) {
		return ErrResource
	}
	return nil
}

// 返回实际分组数量；解析和匹配仍交给固定上游，不重写 Geo 规则。
func validateGeoProto(data []byte, site bool) (int, error) {
	if len(data) == 0 || len(data) > MaxResourceSize {
		return 0, ErrResource
	}
	b := geoProtoBudget{fields: maxGeoProtoFields}
	groups := map[string]struct{}{}
	err := visitGeoProto(data, &b.fields, func(f geoProtoField) error {
		if f.number != 1 {
			return nil
		}
		if f.kind != protowire.BytesType {
			return ErrResource
		}
		var code string
		err := visitGeoProto(f.bytes, &b.fields, func(entry geoProtoField) error {
			switch entry.number {
			case 1:
				if entry.kind != protowire.BytesType || !validGeoText(entry.bytes, 512) {
					return ErrResource
				}
				code = strings.ToLower(string(entry.bytes))
			case 2:
				if entry.kind != protowire.BytesType {
					return ErrResource
				}
				if site {
					return b.domain(entry.bytes)
				}
				return b.cidr(entry.bytes)
			case 3:
				if !site && entry.kind != protowire.VarintType {
					return ErrResource
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
		if code == "" {
			return ErrResource
		}
		if _, duplicate := groups[code]; duplicate {
			return ErrResource
		}
		if len(groups) >= 65536 {
			return ErrConfigurationLimit
		}
		groups[code] = struct{}{}
		return nil
	})
	if err != nil {
		return 0, err
	}
	// 固定上游 InitGeoSite/InitGeoIP 用 CN 验证 DAT，缺失时会尝试替换；在进入上游前拒绝。
	if _, exists := groups["cn"]; !exists {
		return 0, ErrResource
	}
	return len(groups), nil
}
