package relaylink

import (
	"context"
	"fmt"
	"net/http"

	"github.com/google/uuid"

	"cobranch.app/kfirs/maxwell/messages/internal/relayapi"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

// Agent is an agent that is signed in to the owner's account.
type Agent struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	// ClientID is the address of the document that describes its app, whose host says whose it is.
	ClientID   string          `json:"clientID"`
	SignInTime store.Timestamp `json:"signInTime"`
	ExpiryTime store.Timestamp `json:"expiryTime"`
	ETag       string          `json:"eTag"`
}

// ListAgents answers the agents that are signed in to the owner's account.
func (l *Link) ListAgents(ctx context.Context) ([]Agent, error) {
	s, err := l.joined()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	response, err := s.client.ListAgentsWithResponse(ctx, nil)
	if err != nil {
		return nil, offline("list the agents", err)
	}
	listed, err := contentOf("list the agents", response, http.StatusOK, response.JSON200)
	if err != nil {
		return nil, err
	}
	agents := []Agent{}
	for _, agent := range *listed {
		agents = append(agents, Agent{
			ID: agent.Id.String(), Name: agent.Name, ClientID: agent.ClientID, SignInTime: store.Timestamp{Time: agent.SignInTime},
			ExpiryTime: store.Timestamp{Time: agent.ExpiryTime}, ETag: agent.ETag,
		})
	}
	return agents, nil
}

// SignOutAgent ends an agent's sign-in, as ListAgents answered it. Its tokens stop working at once.
func (l *Link) SignOutAgent(ctx context.Context, agentID, eTag string) error {
	s, err := l.joined()
	if err != nil {
		return err
	}
	id, err := uuid.Parse(agentID)
	if err != nil {
		return fmt.Errorf("sign out agent %q: %w", agentID, err)
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	response, err := s.client.SignOutAgentWithResponse(ctx, id, &relayapi.SignOutAgentParams{IfMatch: &eTag})
	if err != nil {
		return offline("sign out an agent", err)
	}
	if response.StatusCode() == http.StatusNotFound {
		// It is signed out already.
		return nil
	}
	return checkStatus("sign out an agent", response, http.StatusNoContent)
}
