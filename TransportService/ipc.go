package main

import (
	"encoding/binary"
	"errors"
)

// Audio datagrams arrive from the Swift app over a unixgram socket.
// One datagram carries exactly one Opus packet:
//
//	offset size field
//	0      1    version (= AudioProtocolVersion)
//	1      1    type (= TypeOpus)
//	2      2    frameCount, uint16 LE (samples per channel at 48 kHz, e.g. 960 = 20 ms)
//	4      4    sequence, uint32 LE (wraps)
//	8      8    sampleTime, uint64 LE (48 kHz frames since the stream started)
//	16     n    Opus packet
const (
	AudioProtocolVersion = 1
	TypeOpus             = 1
	AudioHeaderSize      = 16
	MaxOpusPacket        = 1276 // RFC 6716 maximum
	MaxDatagram          = AudioHeaderSize + MaxOpusPacket
)

var (
	errShortPacket = errors.New("datagram shorter than header")
	errVersion     = errors.New("unsupported audio protocol version")
	errType        = errors.New("unsupported packet type")
	errFrames      = errors.New("frame count out of range")
	errPayload     = errors.New("payload empty or too large")
)

type AudioPacket struct {
	FrameCount uint16
	Seq        uint32
	SampleTime uint64
	Payload    []byte
}

// ParseAudioPacket validates and decodes one datagram. Payload aliases buf.
func ParseAudioPacket(buf []byte) (AudioPacket, error) {
	if len(buf) < AudioHeaderSize {
		return AudioPacket{}, errShortPacket
	}
	if buf[0] != AudioProtocolVersion {
		return AudioPacket{}, errVersion
	}
	if buf[1] != TypeOpus {
		return AudioPacket{}, errType
	}
	p := AudioPacket{
		FrameCount: binary.LittleEndian.Uint16(buf[2:4]),
		Seq:        binary.LittleEndian.Uint32(buf[4:8]),
		SampleTime: binary.LittleEndian.Uint64(buf[8:16]),
		Payload:    buf[AudioHeaderSize:],
	}
	// Opus frame sizes at 48 kHz: 2.5 ms (120) .. 120 ms (5760).
	if p.FrameCount < 120 || p.FrameCount > 5760 {
		return AudioPacket{}, errFrames
	}
	if len(p.Payload) == 0 || len(p.Payload) > MaxOpusPacket {
		return AudioPacket{}, errPayload
	}
	return p, nil
}

// EncodeAudioPacket is the inverse of ParseAudioPacket (used by tests).
func EncodeAudioPacket(p AudioPacket) []byte {
	buf := make([]byte, AudioHeaderSize+len(p.Payload))
	buf[0] = AudioProtocolVersion
	buf[1] = TypeOpus
	binary.LittleEndian.PutUint16(buf[2:4], p.FrameCount)
	binary.LittleEndian.PutUint32(buf[4:8], p.Seq)
	binary.LittleEndian.PutUint64(buf[8:16], p.SampleTime)
	copy(buf[AudioHeaderSize:], p.Payload)
	return buf
}
