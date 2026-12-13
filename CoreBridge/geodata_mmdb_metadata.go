package corebridge

import (
	"bytes"
	"encoding/binary"
	"unicode/utf8"
)

var geoMMDBMarker = []byte("\xab\xcd\xefMaxMind.com")

type geoMMDBLayout struct{ nodes, recordBits, ipBits, dataStart, dataEnd int }
type geoMetadataReader struct {
	data      []byte
	remaining int
}

// 元数据先做独立小预算检查，不能让伪造的 languages/description 长度进入反射分配。
func (r *geoMetadataReader) value(offset, depth int) (any, int, error) {
	r.remaining--
	if r.remaining < 0 || depth > 16 {
		return nil, offset, ErrConfigurationLimit
	}
	if offset < 0 || offset >= len(r.data) {
		return nil, offset, ErrResource
	}
	ctrl := r.data[offset]
	offset++
	kind := int(ctrl >> 5)
	if kind == 0 {
		if offset >= len(r.data) {
			return nil, offset, ErrResource
		}
		kind = int(r.data[offset]) + 7
		offset++
	}
	size := int(ctrl & 31)
	if kind == 1 {
		if size >= 29 {
			return nil, offset, ErrResource
		}
		n := ((size >> 3) & 3) + 1
		if n > len(r.data)-offset {
			return nil, offset, ErrResource
		}
		pointer := size & 7
		if n == 4 {
			pointer = 0
		}
		for _, b := range r.data[offset : offset+n] {
			pointer = pointer<<8 | int(b)
		}
		if n == 2 {
			pointer += 2048
		}
		if n == 3 {
			pointer += 526336
		}
		value, _, err := r.value(pointer, depth+1)
		return value, offset + n, err
	}
	if size >= 29 {
		n := size - 28
		if n > len(r.data)-offset {
			return nil, offset, ErrResource
		}
		value := 0
		for _, b := range r.data[offset : offset+n] {
			value = value<<8 | int(b)
		}
		offset += n
		switch size {
		case 29:
			size = 29 + value
		case 30:
			size = 285 + value
		case 31:
			size = 65821 + value
		}
	}
	if kind == 7 {
		if size > 64 {
			return nil, offset, ErrConfigurationLimit
		}
		values := map[string]any{}
		for range size {
			key, next, err := r.value(offset, depth+1)
			if err != nil {
				return nil, offset, err
			}
			offset = next
			text, ok := key.(string)
			if !ok {
				return nil, offset, ErrResource
			}
			if _, duplicate := values[text]; duplicate {
				return nil, offset, ErrResource
			}
			value, next, err := r.value(offset, depth+1)
			if err != nil {
				return nil, offset, err
			}
			offset = next
			values[text] = value
		}
		return values, offset, nil
	}
	if kind == 11 {
		if size > 64 {
			return nil, offset, ErrConfigurationLimit
		}
		values := make([]any, 0, size)
		for range size {
			value, next, err := r.value(offset, depth+1)
			if err != nil {
				return nil, offset, err
			}
			offset = next
			values = append(values, value)
		}
		return values, offset, nil
	}
	if kind == 14 {
		if size > 1 {
			return nil, offset, ErrResource
		}
		return size == 1, offset, nil
	}
	if size > len(r.data)-offset {
		return nil, offset, ErrResource
	}
	body := r.data[offset : offset+size]
	next := offset + size
	switch kind {
	case 2:
		if size > 4096 || !utf8.Valid(body) {
			return nil, offset, ErrResource
		}
		return string(body), next, nil
	case 5, 6, 9:
		maximum := 8
		if kind == 5 {
			maximum = 2
		}
		if kind == 6 {
			maximum = 4
		}
		if size > maximum {
			return nil, offset, ErrResource
		}
		var value uint64
		for _, b := range body {
			value = value<<8 | uint64(b)
		}
		return value, next, nil
	case 3:
		if size > 4096 {
			return nil, offset, ErrConfigurationLimit
		}
		return body, next, nil
	case 4:
		if size != 8 {
			return nil, offset, ErrResource
		}
		return nil, next, nil
	case 8:
		if size > 4 {
			return nil, offset, ErrResource
		}
		return nil, next, nil
	case 10:
		if size > 16 {
			return nil, offset, ErrResource
		}
		return nil, next, nil
	case 15:
		if size != 4 {
			return nil, offset, ErrResource
		}
		return nil, next, nil
	default:
		return nil, offset, ErrResource
	}
}
func geoMMDBMetadata(data []byte) (geoMMDBLayout, error) {
	layout := geoMMDBLayout{}
	marker := bytes.LastIndex(data, geoMMDBMarker)
	if marker < 16 || len(data)-marker-len(geoMMDBMarker) > 65536 {
		return layout, ErrResource
	}
	r := geoMetadataReader{data: data[marker+len(geoMMDBMarker):], remaining: 1024}
	root, _, err := r.value(0, 0)
	if err != nil {
		return layout, err
	}
	meta, ok := root.(map[string]any)
	if !ok {
		return layout, ErrResource
	}
	nodes, nok := meta["node_count"].(uint64)
	record, rok := meta["record_size"].(uint64)
	ip, iok := meta["ip_version"].(uint64)
	major := meta["binary_format_major_version"]
	minor := meta["binary_format_minor_version"]
	if !nok || !rok || !iok || nodes < 1 || nodes > 2*1024*1024 ||
		(record != 24 && record != 28 && record != 32) || (ip != 4 && ip != 6) ||
		major != uint64(2) || minor != uint64(0) {
		return layout, ErrResource
	}
	width := int(record / 4)
	if nodes > uint64((marker-16)/width) {
		return layout, ErrResource
	}
	treeSize := int(nodes) * width
	if !bytes.Equal(data[treeSize:treeSize+16], make([]byte, 16)) {
		return layout, ErrResource
	}
	addressBits := 32
	if ip == 6 {
		addressBits = 128
	}
	return geoMMDBLayout{nodes: int(nodes), recordBits: int(record), ipBits: addressBits, dataStart: treeSize + 16, dataEnd: marker}, nil
}
func geoMMDBChildren(data []byte, layout geoMMDBLayout, node int) (int, int) {
	position := node * (layout.recordBits / 4)
	b := data[position:]
	switch layout.recordBits {
	case 24:
		return int(b[0])<<16 | int(b[1])<<8 | int(b[2]), int(b[3])<<16 | int(b[4])<<8 | int(b[5])
	case 28:
		return int(b[3]&0xf0)<<20 | int(b[0])<<16 | int(b[1])<<8 | int(b[2]), int(b[3]&15)<<24 | int(b[4])<<16 | int(b[5])<<8 | int(b[6])
	default:
		return int(binary.BigEndian.Uint32(b)), int(binary.BigEndian.Uint32(b[4:]))
	}
}

// 只走可达节点，拒绝循环、越界、超深与过多记录；不依赖可能展开巨大 DAG 的 Networks 迭代。
func geoMMDBOffsets(data []byte, layout geoMMDBLayout) (map[uintptr]struct{}, error) {
	states := make([]byte, layout.nodes)
	heights := make([]byte, layout.nodes)
	offsets := map[uintptr]struct{}{}
	var visit func(int, int) (int, error)
	visit = func(node, depth int) (int, error) {
		if node == layout.nodes {
			return 0, nil
		}
		if node > layout.nodes {
			offset := node - layout.nodes - 16
			if offset < 0 || offset >= layout.dataEnd-layout.dataStart {
				return 0, ErrResource
			}
			offsets[uintptr(offset)] = struct{}{}
			if len(offsets) > 262144 {
				return 0, ErrConfigurationLimit
			}
			return 0, nil
		}
		if depth >= layout.ipBits || states[node] == 1 {
			return 0, ErrResource
		}
		if states[node] == 2 {
			if depth+int(heights[node]) > layout.ipBits {
				return 0, ErrResource
			}
			return int(heights[node]), nil
		}
		states[node] = 1
		left, right := geoMMDBChildren(data, layout, node)
		a, err := visit(left, depth+1)
		if err != nil {
			return 0, err
		}
		b, err := visit(right, depth+1)
		if err != nil {
			return 0, err
		}
		height := max(a, b) + 1
		if depth+height > layout.ipBits {
			return 0, ErrResource
		}
		heights[node] = byte(height)
		states[node] = 2
		return height, nil
	}
	if _, err := visit(0, 0); err != nil {
		return nil, err
	}
	return offsets, nil
}
