package assets

import (
	"context"

	"github.com/majd/ipatool/v2/internal/progress"
)

func WithProgress(ctx context.Context, report func(string)) context.Context {
	return progress.WithContext(ctx, report)
}

func reportProgress(ctx context.Context, message string) {
	progress.Report(ctx, message)
}

// The sparse restore image has no known transfer total. Count opening the
// archive, each prepared file and the final validated cache commit instead.
func componentStep(ctx context.Context, completed int) {
	if report := progress.Counter(ctx); report != nil {
		report("components", "正在准备认证组件", int64(completed), int64(len(requiredFiles)+2))
	}
}
