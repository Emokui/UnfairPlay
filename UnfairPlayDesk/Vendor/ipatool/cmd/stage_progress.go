package cmd

import (
	"strings"
	"sync"
	"time"
)

// Log elapsed wall time without retaining account data or adding polling.
func newStageReporter() func(string) {
	var started, previous time.Time
	var mu sync.Mutex
	return func(message string) {
		if dependencies.Logger == nil {
			return
		}
		mu.Lock()
		defer mu.Unlock()
		if strings.HasPrefix(message, "正在下载 Apple 组件 ·") {
			dependencies.Logger.Log().Str("phase", "transfer").Msg(message)
			return
		}
		now := time.Now()
		if started.IsZero() {
			started = now
			previous = now
		}
		dependencies.Logger.Log().Str("phase", "stage").Int64("elapsed_ms", now.Sub(started).Milliseconds()).Int64("previous_stage_ms", now.Sub(previous).Milliseconds()).Msg(message)
		previous = now
	}
}
