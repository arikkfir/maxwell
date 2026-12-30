package agenttools

import (
	"reflect"
	"slices"
	"time"

	"github.com/google/jsonschema-go/jsonschema"
	"github.com/google/uuid"
)

// valueSchemas are the schemas of the types that take only some values.
var valueSchemas = map[reflect.Type]*jsonschema.Schema{
	reflect.TypeFor[Folder]():       enum(FolderInbox, FolderArchive, FolderSpam, FolderBlocked),
	reflect.TypeFor[TargetFolder](): enum(TargetFolderInbox, TargetFolderArchive, TargetFolderBlocked),
	reflect.TypeFor[SenderKind]():   enum(SenderKindContact, SenderKindNumber, SenderKindShortCode, SenderKindName),
	reflect.TypeFor[Protocol]():     enum(ProtocolSMS, ProtocolRCS),
	reflect.TypeFor[Order]():        enum(OrderNewest, OrderOldest, OrderMostMessages),
	reflect.TypeFor[Direction]():    enum(DirectionSent, DirectionReceived),
	reflect.TypeFor[ReadState]():    enum(ReadStateRead, ReadStateUnread),
	reflect.TypeFor[uuid.UUID]():    {Type: "string", Format: "uuid"},
	reflect.TypeFor[time.Time]():    {Type: "string", Format: "date-time"},
}

// bounds are the least and the most that a list holds or a number is.
type bounds struct{ min, max int }

// defaultListBounds hold for the lists whose tool gives them none, such as a filter's.
var defaultListBounds = bounds{1, 100}

// enum is the schema of a string that is one of the values.
func enum[T ~string](values ...T) *jsonschema.Schema {
	schema := &jsonschema.Schema{Type: "string"}
	for _, value := range values {
		schema.Enum = append(schema.Enum, string(value))
	}
	return schema
}

// schemaFor is the schema of an input, with the bounds of some of its properties. The types are this package's own, so one
// that has no schema is a bug.
func schemaFor[T any](propertyBounds map[string]bounds) *jsonschema.Schema {
	schema, err := jsonschema.For[T](&jsonschema.ForOptions{TypeSchemas: valueSchemas})
	if err != nil {
		panic(err)
	}
	tidy(schema, propertyBounds)
	return schema
}

// tidy sets the bounds, here and in what the schema holds. It also takes null out of the types, which the library adds to
// every list and pointer: an agent leaves out what it doesn't give.
func tidy(schema *jsonschema.Schema, propertyBounds map[string]bounds) {
	for name, property := range schema.Properties {
		tidy(property, propertyBounds)
		limits, isBounded := propertyBounds[name]
		switch property.Type {
		case "array":
			if !isBounded {
				limits = defaultListBounds
			}
			property.MinItems, property.MaxItems = &limits.min, &limits.max
		case "integer":
			if isBounded {
				property.Minimum, property.Maximum = jsonschema.Ptr(float64(limits.min)), jsonschema.Ptr(float64(limits.max))
			}
		}
	}
	if schema.Items != nil {
		tidy(schema.Items, propertyBounds)
	}
	if i := slices.Index(schema.Types, "null"); i >= 0 {
		schema.Type, schema.Types = schema.Types[1-i], nil
	}
}
