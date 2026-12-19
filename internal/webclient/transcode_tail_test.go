package webclient

import (
	"io"
	"strings"
	"testing"
)

func TestTranscodeErrorTail(t *testing.T) {
	var stderr tail
	input := strings.Repeat("x", 1<<16) + "end"
	// 隐藏 strings.Reader 的 WriteTo，覆盖子进程管道走 io.Copy 的路径。
	n, err := io.Copy(&stderr, struct{ io.Reader }{strings.NewReader(input)})
	if err != nil || n != int64(len(input)) {
		t.Fatalf("转码日志未读完，读取 %d 字节，错误 %v", n, err)
	}
	if stderr.String() != input[len(input)-2048:] {
		t.Fatal("转码日志应只保留最后 2 KiB")
	}
}
