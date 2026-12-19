package progress

import "context"

type key struct{}

func WithContext(ctx context.Context, report func(string)) context.Context {
	return context.WithValue(ctx, key{}, report)
}
func Report(ctx context.Context, message string) {
	if report, ok := ctx.Value(key{}).(func(string)); ok && report != nil {
		report(message)
	}
}

// Counts reports a measured unit of work. A negative total denotes an
// unknown Content-Length, so the client can show byte counts without a ratio.
type Counts func(phase, message string, completed, total int64)
type countsKey struct{}

func WithCounts(ctx context.Context, callback Counts) context.Context {
	return context.WithValue(ctx, countsKey{}, callback)
}

func Counter(ctx context.Context) Counts {
	report, _ := ctx.Value(countsKey{}).(Counts)
	return report
}
