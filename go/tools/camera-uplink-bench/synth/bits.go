package synth

// bitWriter writes the few H.264 header fields the generator needs.
type bitWriter struct {
	data []byte
	free uint
}

func (w *bitWriter) bit(value uint) {
	if w.free == 0 {
		w.data = append(w.data, 0)
		w.free = 8
	}
	w.free--
	w.data[len(w.data)-1] |= byte(value&1) << w.free
}

func (w *bitWriter) bits(value, count uint) {
	for ; count > 0; count-- {
		w.bit(value >> (count - 1))
	}
}

// ue writes an unsigned Exp-Golomb value.
func (w *bitWriter) ue(value uint) {
	length := uint(0)
	for (value+1)>>(length+1) != 0 {
		length++
	}
	w.bits(0, length)
	w.bits(value+1, length+1)
}

func (w *bitWriter) trailing() []byte {
	w.bit(1)
	w.free = 0
	return w.data
}

// sps describes 1920x1080 baseline level 4.0 without picture reordering.
func sps() []byte {
	w := &bitWriter{data: []byte{0x67, 66, 0xc0, 40}}
	w.ue(0) // seq_parameter_set_id
	w.ue(4) // log2_max_frame_num: 8 bits
	w.ue(2) // pic_order_cnt_type: output order is decode order
	w.ue(1) // max_num_ref_frames
	w.bit(0)
	w.ue(119) // 120 macroblocks wide
	w.ue(67)  // 68 macroblocks high
	w.bit(1)  // frame_mbs_only
	w.bit(1)  // direct_8x8_inference
	w.bit(1)  // frame_cropping: 1088 to 1080
	w.ue(0)
	w.ue(0)
	w.ue(0)
	w.ue(4)
	w.bit(0) // no VUI
	return w.trailing()
}

func pps() []byte {
	w := &bitWriter{data: []byte{0x68}}
	w.ue(0)
	w.ue(0)
	w.bits(0, 2) // CAVLC, no field order
	w.ue(0)      // one slice group
	w.ue(0)
	w.ue(0)
	w.bits(0, 3) // no weighted prediction
	w.ue(0)
	w.ue(0)
	w.ue(0)
	w.bit(1) // deblocking control present
	w.bits(0, 2)
	return w.trailing()
}

// sliceHeader is a valid header for the whole picture. The bytes after it are
// filler, not macroblocks: the stream can be parsed and packetized, not viewed.
func sliceHeader(keyframe bool, frameNumber uint) []byte {
	w := &bitWriter{data: []byte{0x41}}
	sliceType := uint(5) // P
	if keyframe {
		w.data[0] = 0x65
		sliceType = 7 // I
	}
	w.ue(0)
	w.ue(sliceType)
	w.ue(0)
	w.bits(frameNumber, 8)
	if keyframe {
		w.ue(0)      // idr_pic_id
		w.bits(0, 2) // reference picture marking
	} else {
		w.bits(0, 3) // default reference list and marking
	}
	w.ue(0) // slice_qp_delta
	w.ue(1) // deblocking off
	w.free = 0
	return w.data
}
