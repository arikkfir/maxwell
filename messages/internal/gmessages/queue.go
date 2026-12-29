package gmessages

import (
	"sync"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"

	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// clientEvent is an event with the client it is of, since one that was replaced may still tell of some.
type clientEvent struct {
	client *libgm.Client
	event  any
	// moment is when it came.
	moment store.Moment
}

// eventQueue holds events until Run handles them. It has no limit, since libgm's handler must not block.
type eventQueue struct {
	// ready holds a value while there are events.
	ready chan struct{}

	mutex  sync.Mutex
	events []clientEvent
}

func newEventQueue() *eventQueue {
	return &eventQueue{ready: make(chan struct{}, 1)}
}

func (q *eventQueue) add(client *libgm.Client, event any) {
	q.mutex.Lock()
	q.events = append(q.events, clientEvent{client, event, store.Now()})
	q.mutex.Unlock()
	select {
	case q.ready <- struct{}{}:
	default:
		// It is known already.
	}
}

func (q *eventQueue) takeAll() []clientEvent {
	q.mutex.Lock()
	defer q.mutex.Unlock()
	events := q.events
	q.events = nil
	return events
}
