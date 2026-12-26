package main

import (
	_ "embed"
	"net"
	"syscall"
	"unsafe"
)

//go:embed approve.html
var page string

func wide(s string) *uint16 { p, _ := syscall.UTF16PtrFromString(s); return p }

func dialog(message string) {
	syscall.NewLazyDLL("user32.dll").NewProc("MessageBoxW").Call(0, uintptr(unsafe.Pointer(wide(message))), uintptr(unsafe.Pointer(wide("MN56 fal 승인"))), 0x10000)
}

func exclusive(_, _ string, raw syscall.RawConn) error {
	var result error
	err := raw.Control(func(fd uintptr) {
		const soExclusiveAddrUse = -5
		result = syscall.SetsockoptInt(syscall.Handle(fd), syscall.SOL_SOCKET, soExclusiveAddrUse, 1)
	})
	if err != nil {
		return err
	}
	return result
}

func main() {
	server, err := start(page, net.ListenConfig{Control: exclusive})
	if err != nil {
		dialog("시작 중단 · 페이지 무결성 또는 IPv4/IPv6 포트 8765를 확인하세요. 기존 탭은 사용하지 마세요.")
		return
	}
	defer server.Close()
	code, _, _ := syscall.NewLazyDLL("shell32.dll").NewProc("ShellExecuteW").Call(0, uintptr(unsafe.Pointer(wide("open"))), uintptr(unsafe.Pointer(wide(origin+"/"))), 0, 0, 1)
	if code <= 32 {
		server.Close()
		dialog("브라우저 열기 실패 · 서버 종료")
		return
	}
	dialog("http://localhost:8765/ 주소를 확인하세요.\n승인 탭을 먼저 닫고 [확인]을 누르면 서버가 종료됩니다.")
}
