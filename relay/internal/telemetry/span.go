package telemetry

import (
	"context"

	"github.com/google/uuid"
	"go.opentelemetry.io/otel/attribute"
	"go.opentelemetry.io/otel/codes"
	"go.opentelemetry.io/otel/trace"
)

// StartSpan starts a span, and answers what ends it with the operation's error, or nil.
func StartSpan(ctx context.Context, tracer trace.Tracer, name string, options ...trace.SpanStartOption) (context.Context, func(error)) {
	ctx, span := tracer.Start(ctx, name, options...) //nolint:spancheck // the function it answers ends it
	return ctx, func(err error) {                    //nolint:spancheck // as above
		if err != nil {
			span.RecordError(err)
			span.SetStatus(codes.Error, "failed")
		}
		span.End()
	}
}

// OfAccount names the account that a span acts on.
func OfAccount(accountID uuid.UUID) trace.SpanStartOption {
	return trace.WithAttributes(attribute.String("enduser.id", accountID.String()))
}
