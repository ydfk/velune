package corebridge

import (
	"math/big"
	"unicode/utf8"
)

type geoRecordContainer struct {
	array     []any
	object    map[string]any
	key       string
	expectKey bool
	expected  int
	count     int
}
type geoRecordReader struct {
	stack       []geoRecordContainer
	root        any
	rootSet     bool
	visits      int
	totalVisits *int
}

// 固定上游 MMDB 解码器接受此结构接口；所有容器在分配之前检查数量和深度。
func (r *geoRecordReader) ShouldSkip(uintptr) (bool, error) {
	r.visits++
	*r.totalVisits++
	if r.visits > 4096 || *r.totalVisits > maxGeoProtoFields {
		return false, ErrConfigurationLimit
	}
	return false, nil
}
func (r *geoRecordReader) StartSlice(size uint) error {
	if size > 256 || len(r.stack) >= 16 {
		return ErrConfigurationLimit
	}
	r.stack = append(r.stack, geoRecordContainer{array: make([]any, 0, int(size)), expected: int(size)})
	return nil
}
func (r *geoRecordReader) StartMap(size uint) error {
	if size > 256 || len(r.stack) >= 16 {
		return ErrConfigurationLimit
	}
	r.stack = append(r.stack, geoRecordContainer{object: make(map[string]any, int(size)), expectKey: true, expected: 2 * int(size)})
	return nil
}
func (r *geoRecordReader) End() error {
	if len(r.stack) == 0 {
		return ErrResource
	}
	item := r.stack[len(r.stack)-1]
	r.stack = r.stack[:len(r.stack)-1]
	if item.count != item.expected {
		return ErrResource
	}
	if item.object != nil {
		return r.scalar(item.object)
	}
	return r.scalar(item.array)
}
func (r *geoRecordReader) scalar(value any) error {
	if len(r.stack) == 0 {
		if r.rootSet {
			return ErrResource
		}
		r.root = value
		r.rootSet = true
		return nil
	}
	parent := &r.stack[len(r.stack)-1]
	parent.count++
	if parent.count > parent.expected {
		return ErrResource
	}
	if parent.object == nil {
		parent.array = append(parent.array, value)
		return nil
	}
	if parent.expectKey {
		key, ok := value.(string)
		if !ok {
			return ErrResource
		}
		if _, duplicate := parent.object[key]; duplicate {
			return ErrResource
		}
		parent.key = key
		parent.expectKey = false
	} else {
		parent.object[parent.key] = value
		parent.expectKey = true
	}
	return nil
}
func (r *geoRecordReader) String(value string) error {
	if len(value) > 4096 || !utf8.ValidString(value) {
		return ErrResource
	}
	return r.scalar(value)
}
func (r *geoRecordReader) Bytes(value []byte) error {
	if len(value) > 4096 {
		return ErrConfigurationLimit
	}
	return r.scalar(value)
}
func (r *geoRecordReader) Float64(v float64) error  { return r.scalar(v) }
func (r *geoRecordReader) Float32(v float32) error  { return r.scalar(v) }
func (r *geoRecordReader) Uint16(v uint16) error    { return r.scalar(uint64(v)) }
func (r *geoRecordReader) Uint32(v uint32) error    { return r.scalar(uint64(v)) }
func (r *geoRecordReader) Uint64(v uint64) error    { return r.scalar(v) }
func (r *geoRecordReader) Int32(v int32) error      { return r.scalar(v) }
func (r *geoRecordReader) Uint128(v *big.Int) error { return r.scalar(v) }
func (r *geoRecordReader) Bool(v bool) error        { return r.scalar(v) }
