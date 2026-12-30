package tunnel

import (
	"context"
	"errors"
	"testing"
	"testing/synctest"
	"time"

	"github.com/google/uuid"
)

// asked is how an agent's request ended.
type asked struct {
	answer Answer
	err    error
	time   time.Time
}

// ask makes a request in the background.
func ask(ctx context.Context, s *Service, accountID uuid.UUID, tool string) (uuid.UUID, <-chan asked) {
	id, result := uuid.New(), make(chan asked, 1)
	go func() {
		answer, err := s.Ask(ctx, accountID, Request{ID: id, Tool: tool})
		result <- asked{answer, err, time.Now()}
	}()
	synctest.Wait()
	return id, result
}

func TestAnswerReachesTheAgentThatAsked(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, accountID, otherID := New(), uuid.New(), uuid.New()
		id, result := ask(t.Context(), s, accountID, "list_contacts")
		if request, isFound := s.Next(t.Context(), otherID); isFound {
			t.Fatalf("another account's Mac took %+v", request)
		}
		request, isFound := s.Next(t.Context(), accountID)
		if !isFound || request.ID != id || request.Tool != "list_contacts" {
			t.Fatalf("the Mac took %+v, %t", request, isFound)
		}
		if err := s.Answer(t.Context(), otherID, id, Answer{Text: "theirs"}); !errors.Is(err, ErrNotAwaited) {
			t.Errorf("another account's answer: %v", err)
		}
		if err := s.Answer(t.Context(), accountID, id, Answer{Text: "yours"}); err != nil {
			t.Fatal(err)
		}
		if got := <-result; got.err != nil || got.answer.Text != "yours" {
			t.Errorf("the agent got %+v", got)
		}
		if err := s.Answer(t.Context(), accountID, id, Answer{Text: "again"}); !errors.Is(err, ErrNotAwaited) {
			t.Errorf("a second answer: %v", err)
		}
	})
}

func TestPullTakesARequestThatComesWhileItWaits(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, accountID, taken := New(), uuid.New(), make(chan Request, 1)
		go func() {
			request, _ := s.Next(t.Context(), accountID)
			taken <- request
		}()
		time.Sleep(10 * time.Second)
		ctx, cancel := context.WithCancel(t.Context())
		id, result := ask(ctx, s, accountID, "list_contacts")
		if request := <-taken; request.ID != id {
			t.Errorf("took %+v", request)
		}
		cancel()
		if got := <-result; !errors.Is(got.err, ErrUnanswered) {
			t.Errorf("an agent that gave up got %+v", got)
		}
		if err := s.Answer(t.Context(), accountID, id, Answer{}); !errors.Is(err, ErrNotAwaited) {
			t.Errorf("an answer to an agent that gave up: %v", err)
		}
	})
}

func TestMacThatClosedItsPullIsOfflineAtOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, accountID := New(), uuid.New()
		id, taken := ask(t.Context(), s, accountID, "send_messages")
		if request, _ := s.Next(t.Context(), accountID); request.ID != id {
			t.Fatalf("took %+v", request)
		}
		pull, closePull := context.WithCancel(t.Context())
		go s.Next(pull, accountID)
		synctest.Wait()
		start := time.Now()
		closePull()
		if got := <-taken; !errors.Is(got.err, ErrUnanswered) || got.time != start {
			t.Errorf("a request that the Mac took ended with %+v", got)
		}
		if _, result := ask(t.Context(), s, accountID, "list_contacts"); !errors.Is((<-result).err, ErrOffline) {
			t.Error("the next request didn't end at once")
		}
		go s.Next(t.Context(), accountID)
		synctest.Wait()
		if _, err := s.enqueue(accountID, Request{}); err != nil {
			t.Errorf("after the next pull: %v", err)
		}
	})
}

func TestMacThatPullsFromAnotherNetworkStaysOnline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, accountID := New(), uuid.New()
		oldPull, closeOldPull := context.WithCancel(t.Context())
		go s.Next(oldPull, accountID)
		go s.Next(t.Context(), accountID)
		synctest.Wait()
		closeOldPull()
		synctest.Wait()
		if _, err := s.enqueue(accountID, Request{}); err != nil {
			t.Error(err)
		}
	})
}

func TestMacThatStoppedPullingIsOffline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, accountID, start := New(), uuid.New(), time.Now()
		if _, isFound := s.Next(t.Context(), accountID); isFound || time.Since(start) != PullTimeout {
			t.Errorf("an empty pull took %s", time.Since(start))
		}
		start = time.Now()
		_, result := ask(t.Context(), s, accountID, "list_contacts")
		if got := <-result; !errors.Is(got.err, ErrOffline) || got.time.Sub(start) != answerTimeout {
			t.Errorf("ended with %+v after %s", got, got.time.Sub(start))
		}
		other := uuid.New()
		time.Sleep(silenceTimeout)
		if _, err := s.enqueue(other, Request{}); !errors.Is(err, ErrOffline) {
			t.Errorf("a Mac that never pulled: %v", err)
		}
	})
}

func TestAccountHasOnlySoManyRequestsWaiting(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, accountID := New(), uuid.New()
		ctx, cancel := context.WithCancel(t.Context())
		for range maxWaitingCount {
			ask(ctx, s, accountID, "list_contacts")
		}
		if _, result := ask(ctx, s, accountID, "list_contacts"); !errors.Is((<-result).err, ErrBusy) {
			t.Error("one request too many didn't end at once")
		}
		if _, err := s.enqueue(uuid.New(), Request{}); err != nil {
			t.Errorf("another account: %v", err)
		}
		cancel()
	})
}

func TestStoppingEndsEveryWait(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, accountID, isPulled := New(), uuid.New(), make(chan bool, 1)
		_, taken := ask(t.Context(), s, accountID, "send_messages")
		if _, isFound := s.Next(t.Context(), accountID); !isFound {
			t.Fatal("the Mac took nothing")
		}
		_, left := ask(t.Context(), s, accountID, "list_contacts")
		go func() {
			_, isFound := s.Next(t.Context(), uuid.New())
			isPulled <- isFound
		}()
		synctest.Wait()
		s.Close()
		if got := <-taken; !errors.Is(got.err, ErrUnanswered) {
			t.Errorf("the request that the Mac took ended with %v", got.err)
		}
		if got := <-left; !errors.Is(got.err, ErrOffline) {
			t.Errorf("the request that waited ended with %v", got.err)
		}
		if <-isPulled {
			t.Error("the pull took a request")
		}
	})
}

// The agent may repeat a call that it is told never happened, so the Mac must not have it.
func TestCallThatTheMacTookIsNeverSaidNotToHaveHappened(t *testing.T) {
	for name, end := range map[string]func(s *Service, cancel context.CancelFunc){
		"the relay stops":    func(s *Service, _ context.CancelFunc) { s.Close() },
		"the agent gives up": func(_ *Service, cancel context.CancelFunc) { cancel() },
	} {
		t.Run(name, func(t *testing.T) {
			for range 5000 {
				s, accountID, asking := New(), uuid.New(), make(chan error, 1)
				ctx, cancel := context.WithCancel(t.Context())
				go func() {
					_, err := s.Ask(ctx, accountID, Request{Tool: "send_messages"})
					asking <- err
				}()
				ending := make(chan struct{})
				go func() {
					end(s, cancel)
					close(ending)
				}()
				pull, closePull := context.WithTimeout(t.Context(), time.Millisecond)
				_, isTaken := s.Next(pull, accountID)
				<-ending
				err := <-asking
				closePull()
				cancel()
				if isTaken != errors.Is(err, ErrUnanswered) {
					t.Fatalf("the Mac took the call: %t, and the agent was told %v", isTaken, err)
				}
			}
		})
	}
}

func TestDropEndsThePullsOfTheMacBefore(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s, accountID, taken := New(), uuid.New(), make(chan bool, 1)
		go func() {
			_, isFound := s.Next(t.Context(), accountID)
			taken <- isFound
		}()
		synctest.Wait()
		s.Drop(accountID)
		if _, result := ask(t.Context(), s, accountID, "list_contacts"); !errors.Is((<-result).err, ErrOffline) {
			t.Error("a call before the next Mac came didn't end at once")
		}
		if <-taken {
			t.Error("the Mac before took a call")
		}
		go s.Next(t.Context(), accountID)
		synctest.Wait()
		if _, err := s.enqueue(accountID, Request{}); err != nil {
			t.Errorf("the next Mac: %v", err)
		}
	})
}
