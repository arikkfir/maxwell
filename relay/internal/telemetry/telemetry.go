// Package telemetry sets up the relay's logs and traces. Logs are JSON with Cloud Logging's field names in a pod, so that
// an error reaches Error Reporting, and text elsewhere. Traces go over OTLP to wherever OpenTelemetry's own variables say,
// or nowhere. Neither ever holds what an agent asked or a Mac answered.
package telemetry

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"

	"go.opentelemetry.io/otel"
	"go.opentelemetry.io/otel/exporters/otlp/otlptrace/otlptracehttp"
	"go.opentelemetry.io/otel/propagation"
	"go.opentelemetry.io/otel/sdk/resource"
	sdktrace "go.opentelemetry.io/otel/sdk/trace"
	semconv "go.opentelemetry.io/otel/semconv/v1.43.0"
	"go.opentelemetry.io/otel/trace"
)

// errorEventType has Error Reporting take a log entry for an error, though it holds no stack.
const errorEventType = "type.googleapis.com/google.devtools.clouderrorreporting.v1beta1.ReportedErrorEvent"

// Config says where the relay runs.
type Config struct {
	Version string
	// Namespace is the pod's in Kubernetes. Elsewhere it is empty, and logs are text.
	Namespace string
	// ProjectID is the Google Cloud project whose traces the logs link to.
	ProjectID string
}

// Setup installs the process's logger, tracer and propagator, and answers what sends the last spans before it ends.
func Setup(ctx context.Context, config Config, out io.Writer) (shutdown func(context.Context) error, err error) {
	slog.SetDefault(slog.New(newLogHandler(config, out)))
	environment := "local"
	if config.Namespace != "" {
		environment = "production"
	}
	described, err := resource.New(ctx, resource.WithTelemetrySDK(), resource.WithAttributes(
		semconv.ServiceName("maxwell-relay"), semconv.ServiceNamespace(config.Namespace), semconv.ServiceVersion(config.Version),
		semconv.DeploymentEnvironmentNameKey.String(environment)))
	if err != nil {
		return nil, fmt.Errorf("describe the relay to OpenTelemetry: %w", err)
	}
	options := []sdktrace.TracerProviderOption{sdktrace.WithResource(described)}
	if os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT") == "" {
		// Requests still get trace IDs, which name them in the logs.
		options = append(options, sdktrace.WithSampler(sdktrace.NeverSample()))
	} else {
		exporter, err := otlptracehttp.New(ctx)
		if err != nil {
			return nil, fmt.Errorf("make the traces' exporter: %w", err)
		}
		options = append(options, sdktrace.WithBatcher(exporter))
	}
	provider := sdktrace.NewTracerProvider(options...)
	otel.SetTracerProvider(provider)
	otel.SetTextMapPropagator(propagation.TraceContext{})
	otel.SetErrorHandler(otel.ErrorHandlerFunc(func(err error) {
		slog.WarnContext(context.Background(), "OpenTelemetry failed", "error", err)
	}))
	return func(ctx context.Context) error { return errors.Join(provider.ForceFlush(ctx), provider.Shutdown(ctx)) }, nil
}

func newLogHandler(config Config, out io.Writer) slog.Handler {
	if config.Namespace == "" {
		return slog.NewTextHandler(out, nil)
	}
	options := &slog.HandlerOptions{ReplaceAttr: func(groups []string, attr slog.Attr) slog.Attr {
		if len(groups) > 0 {
			return attr
		}
		switch attr.Key {
		case slog.TimeKey:
			attr.Key = "timestamp"
		case slog.MessageKey:
			attr.Key = "message"
		case slog.LevelKey:
			attr.Key = "severity"
			if attr.Value.String() == slog.LevelWarn.String() {
				attr.Value = slog.StringValue("WARNING")
			}
		}
		return attr
	}}
	handler := slog.NewJSONHandler(out, options).WithAttrs([]slog.Attr{
		slog.Group("serviceContext", "service", "maxwell-relay", "version", config.Version),
	})
	return cloudHandler{Handler: handler, projectID: config.ProjectID}
}

// cloudHandler adds a record's trace and, to an error, what makes Error Reporting take it.
type cloudHandler struct {
	slog.Handler
	projectID string
}

func (h cloudHandler) Handle(ctx context.Context, record slog.Record) error {
	if span := trace.SpanContextFromContext(ctx); span.IsValid() {
		record.AddAttrs(
			slog.String("logging.googleapis.com/trace", "projects/"+h.projectID+"/traces/"+span.TraceID().String()),
			slog.String("logging.googleapis.com/spanId", span.SpanID().String()),
			slog.Bool("logging.googleapis.com/trace_sampled", span.IsSampled()))
	}
	if record.Level >= slog.LevelError {
		record.AddAttrs(slog.String("@type", errorEventType))
	}
	return h.Handler.Handle(ctx, record) //nolint:wrapcheck // a handler's error is the logger's
}

func (h cloudHandler) WithAttrs(attrs []slog.Attr) slog.Handler {
	return cloudHandler{Handler: h.Handler.WithAttrs(attrs), projectID: h.projectID}
}

func (h cloudHandler) WithGroup(name string) slog.Handler {
	return cloudHandler{Handler: h.Handler.WithGroup(name), projectID: h.projectID}
}
