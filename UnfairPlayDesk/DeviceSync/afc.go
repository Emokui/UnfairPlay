package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"time"
)

const (
	afcMagic            = "CFA6LPAA"
	afcMaxReadFileBytes = 16 * 1024 * 1024

	afcOpStatus      uint64 = 0x01
	afcOpData        uint64 = 0x02
	afcOpReadDir     uint64 = 0x03
	afcOpRemovePath  uint64 = 0x08
	afcOpMakeDir     uint64 = 0x09
	afcOpGetFileInfo uint64 = 0x0A
	afcOpFileOpen    uint64 = 0x0D
	afcOpFileOpenRes uint64 = 0x0E
	afcOpFileRead    uint64 = 0x0F
	afcOpFileWrite   uint64 = 0x10
	afcOpFileClose   uint64 = 0x14

	afcModeReadOnly  uint64 = 0x01
	afcModeWriteOnly uint64 = 0x03 // truncates or creates

	afcErrSuccess        uint64 = 0
	afcErrObjectNotFound uint64 = 8
	afcErrObjectExists   uint64 = 17
)

type AFCClient struct {
	conn      net.Conn
	packetNum uint64
}

func startAFC(lockdown *LockdownClient) (*AFCClient, error) {
	conn, err := lockdown.StartService("com.apple.afc")
	if err != nil {
		return nil, err
	}
	return &AFCClient{conn: conn}, nil
}

func (a *AFCClient) Close() error {
	if a == nil || a.conn == nil {
		return nil
	}
	err := a.conn.Close()
	a.conn = nil
	return err
}

func (a *AFCClient) sendPacket(op uint64, headerData, payload []byte) error {
	var hdr [40]byte
	copy(hdr[0:8], afcMagic)
	entireLen := uint64(40 + len(headerData) + len(payload))
	thisLen := uint64(40 + len(headerData))
	binary.LittleEndian.PutUint64(hdr[8:16], entireLen)
	binary.LittleEndian.PutUint64(hdr[16:24], thisLen)
	binary.LittleEndian.PutUint64(hdr[24:32], a.packetNum)
	binary.LittleEndian.PutUint64(hdr[32:40], op)
	a.packetNum++

	_ = a.conn.SetWriteDeadline(time.Now().Add(30 * time.Second))
	defer a.conn.SetWriteDeadline(time.Time{})
	if _, err := a.conn.Write(hdr[:]); err != nil {
		return err
	}
	if len(headerData) > 0 {
		if _, err := a.conn.Write(headerData); err != nil {
			return err
		}
	}
	if len(payload) > 0 {
		if _, err := a.conn.Write(payload); err != nil {
			return err
		}
	}
	return nil
}

func (a *AFCClient) recvPacket() (uint64, []byte, []byte, error) {
	_ = a.conn.SetReadDeadline(time.Now().Add(30 * time.Second))
	defer a.conn.SetReadDeadline(time.Time{})
	var hdr [40]byte
	if _, err := io.ReadFull(a.conn, hdr[:]); err != nil {
		return 0, nil, nil, err
	}
	if string(hdr[0:8]) != afcMagic {
		return 0, nil, nil, errors.New("AFC 响应魔数不匹配")
	}
	entireLen := binary.LittleEndian.Uint64(hdr[8:16])
	thisLen := binary.LittleEndian.Uint64(hdr[16:24])
	op := binary.LittleEndian.Uint64(hdr[32:40])
	if thisLen < 40 || entireLen < thisLen || entireLen > 64*1024*1024 {
		return 0, nil, nil, fmt.Errorf("AFC 响应长度无效 (entire=%d, this=%d)", entireLen, thisLen)
	}
	headerLen := int(thisLen - 40)
	payloadLen := int(entireLen - thisLen)
	var headerData, payload []byte
	if headerLen > 0 {
		headerData = make([]byte, headerLen)
		if _, err := io.ReadFull(a.conn, headerData); err != nil {
			return 0, nil, nil, err
		}
	}
	if payloadLen > 0 {
		payload = make([]byte, payloadLen)
		if _, err := io.ReadFull(a.conn, payload); err != nil {
			return 0, nil, nil, err
		}
	}
	return op, headerData, payload, nil
}

func afcStatusError(context string, headerData []byte) error {
	if len(headerData) < 8 {
		return fmt.Errorf("AFC %s 返回了空状态", context)
	}
	code := binary.LittleEndian.Uint64(headerData[:8])
	if code == afcErrSuccess {
		return nil
	}
	return &afcError{context: context, code: code}
}

type afcError struct {
	context string
	code    uint64
}

func (e *afcError) Error() string {
	return fmt.Sprintf("AFC %s 失败 (错误码 %d)", e.context, e.code)
}

func cstr(s string) []byte {
	b := make([]byte, len(s)+1)
	copy(b, s)
	return b
}

func (a *AFCClient) FileInfo(remotePath string) (map[string]string, error) {
	if err := a.sendPacket(afcOpGetFileInfo, cstr(remotePath), nil); err != nil {
		return nil, err
	}
	op, hdr, payload, err := a.recvPacket()
	if err != nil {
		return nil, err
	}
	if op == afcOpStatus {
		return nil, afcStatusError("获取文件信息 "+remotePath, hdr)
	}
	if op != afcOpData {
		return nil, fmt.Errorf("AFC 获取文件信息返回未知响应 (%d)", op)
	}
	parts := bytes.Split(bytes.TrimRight(payload, "\x00"), []byte{0})
	info := make(map[string]string, len(parts)/2)
	for i := 0; i+1 < len(parts); i += 2 {
		info[string(parts[i])] = string(parts[i+1])
	}
	return info, nil
}

func (a *AFCClient) FileExists(remotePath string) bool {
	info, err := a.FileInfo(remotePath)
	return err == nil && len(info) > 0
}

func (a *AFCClient) MakeDir(remotePath string) error {
	if err := a.sendPacket(afcOpMakeDir, cstr(remotePath), nil); err != nil {
		return err
	}
	op, hdr, _, err := a.recvPacket()
	if err != nil {
		return err
	}
	if op != afcOpStatus {
		return fmt.Errorf("AFC MakeDir 返回未知响应 (%d)", op)
	}
	statusErr := afcStatusError("创建目录 "+remotePath, hdr)
	var ae *afcError
	if errors.As(statusErr, &ae) && ae.code == afcErrObjectExists {
		return nil
	}
	return statusErr
}

func (a *AFCClient) RemovePath(remotePath string) error {
	if err := a.sendPacket(afcOpRemovePath, cstr(remotePath), nil); err != nil {
		return err
	}
	op, hdr, _, err := a.recvPacket()
	if err != nil {
		return err
	}
	if op != afcOpStatus {
		return nil
	}
	statusErr := afcStatusError("删除路径 "+remotePath, hdr)
	var ae *afcError
	if errors.As(statusErr, &ae) && ae.code == afcErrObjectNotFound {
		return nil
	}
	return statusErr
}

func (a *AFCClient) ReadDir(remotePath string) ([]string, error) {
	if err := a.sendPacket(afcOpReadDir, cstr(remotePath), nil); err != nil {
		return nil, err
	}
	op, hdr, payload, err := a.recvPacket()
	if err != nil {
		return nil, err
	}
	if op == afcOpStatus {
		return nil, afcStatusError("读取目录 "+remotePath, hdr)
	}
	if op != afcOpData {
		return nil, fmt.Errorf("AFC ReadDir 返回未知响应 (%d)", op)
	}
	var names []string
	for _, item := range strings.Split(strings.TrimRight(string(payload), "\x00"), "\x00") {
		if item != "" && item != "." && item != ".." {
			names = append(names, item)
		}
	}
	return names, nil
}

func (a *AFCClient) openFile(remotePath string, mode uint64) (uint64, error) {
	hdr := make([]byte, 8+len(remotePath)+1)
	binary.LittleEndian.PutUint64(hdr[0:8], mode)
	copy(hdr[8:], remotePath)
	if err := a.sendPacket(afcOpFileOpen, hdr, nil); err != nil {
		return 0, err
	}
	op, respHdr, _, err := a.recvPacket()
	if err != nil {
		return 0, err
	}
	if op == afcOpStatus {
		return 0, afcStatusError("打开文件 "+remotePath, respHdr)
	}
	if op != afcOpFileOpenRes || len(respHdr) < 8 {
		return 0, fmt.Errorf("AFC 打开文件 %s 响应异常 (op=%d)", remotePath, op)
	}
	return binary.LittleEndian.Uint64(respHdr[:8]), nil
}

func (a *AFCClient) closeFile(handle uint64) error {
	var hdr [8]byte
	binary.LittleEndian.PutUint64(hdr[:], handle)
	if err := a.sendPacket(afcOpFileClose, hdr[:], nil); err != nil {
		return err
	}
	op, respHdr, _, err := a.recvPacket()
	if err != nil {
		return err
	}
	if op == afcOpStatus {
		return afcStatusError("关闭文件", respHdr)
	}
	return nil
}

func (a *AFCClient) ReadFile(remotePath string) ([]byte, error) {
	handle, err := a.openFile(remotePath, afcModeReadOnly)
	if err != nil {
		return nil, err
	}
	defer a.closeFile(handle)

	var out bytes.Buffer
	const chunkSize uint64 = 64 * 1024
	for {
		var req [16]byte
		binary.LittleEndian.PutUint64(req[0:8], handle)
		binary.LittleEndian.PutUint64(req[8:16], chunkSize)
		if err := a.sendPacket(afcOpFileRead, req[:], nil); err != nil {
			return nil, err
		}
		op, respHdr, payload, err := a.recvPacket()
		if err != nil {
			return nil, err
		}
		if op == afcOpStatus {
			if statusErr := afcStatusError("读取文件 "+remotePath, respHdr); statusErr != nil {
				return nil, statusErr
			}
			break
		}
		if op != afcOpData {
			return nil, fmt.Errorf("AFC 读取文件 %s 响应异常 (op=%d)", remotePath, op)
		}
		if len(payload) == 0 {
			break
		}
		if out.Len()+len(payload) > afcMaxReadFileBytes {
			return nil, fmt.Errorf("AFC 读取文件 %s 超出安全大小上限 (%d MiB)", remotePath, afcMaxReadFileBytes/(1<<20))
		}
		out.Write(payload)
		if uint64(len(payload)) < chunkSize {
			break
		}
	}
	return out.Bytes(), nil
}

func (a *AFCClient) WriteFile(remotePath string, data []byte) error {
	handle, err := a.openFile(remotePath, afcModeWriteOnly)
	if err != nil {
		return err
	}
	var closeErr error
	closed := false
	defer func() {
		if !closed {
			_ = a.closeFile(handle)
		}
	}()

	const chunkSize = 256 * 1024
	var hdr [8]byte
	binary.LittleEndian.PutUint64(hdr[:], handle)
	for offset := 0; offset < len(data); offset += chunkSize {
		end := offset + chunkSize
		if end > len(data) {
			end = len(data)
		}
		if err := a.sendPacket(afcOpFileWrite, hdr[:], data[offset:end]); err != nil {
			return err
		}
		op, respHdr, _, err := a.recvPacket()
		if err != nil {
			return err
		}
		if op != afcOpStatus {
			return fmt.Errorf("AFC 写入文件 %s 响应异常 (op=%d)", remotePath, op)
		}
		if err := afcStatusError("写入文件 "+remotePath, respHdr); err != nil {
			return err
		}
	}
	closed = true
	closeErr = a.closeFile(handle)
	return closeErr
}

var errOperationCancelled = errors.New("操作已取消")

func (a *AFCClient) UploadPinnedFile(pinned *pinnedLocalIPA, remotePath string, cancelCh <-chan struct{}, progress func(sent, total int64)) error {
	if pinned == nil || pinned.file == nil {
		return errors.New("本地 IPA 文件句柄未打开。")
	}
	if err := pinned.verifyUnchanged(); err != nil {
		return err
	}
	total := pinned.stat.Size
	if _, err := pinned.file.Seek(0, io.SeekStart); err != nil {
		return err
	}

	handle, err := a.openFile(remotePath, afcModeWriteOnly)
	if err != nil {
		return err
	}
	closed := false
	defer func() {
		if !closed {
			_ = a.closeFile(handle)
		}
	}()

	buf := make([]byte, 256*1024)
	var hdr [8]byte
	binary.LittleEndian.PutUint64(hdr[:], handle)
	var sent int64
	for {
		select {
		case <-cancelCh:
			return errOperationCancelled
		default:
		}
		n, readErr := pinned.file.Read(buf)
		if n > 0 {
			if sent+int64(n) > total {
				return errors.New("传输期间本地 IPA 文件内容发生变化，已中止上传。")
			}
			if err := a.sendPacket(afcOpFileWrite, hdr[:], buf[:n]); err != nil {
				select {
				case <-cancelCh:
					return errOperationCancelled
				default:
				}
				return err
			}
			op, respHdr, _, err := a.recvPacket()
			if err != nil {
				select {
				case <-cancelCh:
					return errOperationCancelled
				default:
				}
				return err
			}
			if op != afcOpStatus {
				return fmt.Errorf("AFC 上传文件响应异常 (op=%d)", op)
			}
			if err := afcStatusError("上传文件 "+remotePath, respHdr); err != nil {
				return err
			}
			sent += int64(n)
			if progress != nil {
				progress(sent, total)
			}
		}
		if errors.Is(readErr, io.EOF) {
			break
		}
		if readErr != nil {
			return readErr
		}
	}
	if sent != total {
		return errors.New("传输期间本地 IPA 大小发生变化，已中止安装。")
	}
	if err := pinned.verifyUnchanged(); err != nil {
		return err
	}
	closed = true
	return a.closeFile(handle)
}

func (a *AFCClient) UploadLocalFile(localPath, remotePath string, progress func(sent, total int64)) error {
	pinned, err := openPinnedLocalIPA(localPath)
	if err != nil {
		return err
	}
	defer pinned.Close()
	return a.UploadPinnedFile(pinned, remotePath, nil, progress)
}
