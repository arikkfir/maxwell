package server

import (
	"context"
	"errors"
	"log/slog"

	"cobranch.app/kfirs/maxwell/messages/internal/relaylink"
	"cobranch.app/kfirs/maxwell/messages/internal/store"
)

type startConnectingAgentsParameters struct {
	// MacName is what the owner calls this Mac.
	MacName string `json:"macName"`
}

type startConnectingAgentsResult struct {
	// SignInURL is where the owner signs in, in a browser. It ends at an address that the app gives finishConnectingAgents.
	SignInURL string `json:"signInURL"`
}

func (s *Server) startConnectingAgents(_ context.Context, parameters startConnectingAgentsParameters) (any, error) {
	return startConnectingAgentsResult{s.Link.StartJoining(parameters.MacName)}, nil
}

type finishConnectingAgentsParameters struct {
	CallbackURL string `json:"callbackURL"`
}

func (s *Server) finishConnectingAgents(ctx context.Context, parameters finishConnectingAgentsParameters) (any, error) {
	return nil, s.Link.FinishJoining(ctx, parameters.CallbackURL)
}

func (s *Server) connectAgents(_ context.Context, parameters connectParameters) (any, error) {
	return nil, s.Link.Connect([]byte(parameters.Session))
}

type pauseAgentsParameters struct {
	IsPaused bool `json:"isPaused"`
}

func (s *Server) pauseAgents(_ context.Context, parameters pauseAgentsParameters) (any, error) {
	s.Link.SetPaused(parameters.IsPaused)
	return nil, nil
}

// disconnectAgentsResult holds why the relay couldn't be told, if it couldn't.
type disconnectAgentsResult struct {
	RelayProblem string `json:"relayProblem,omitempty"`
}

// disconnectAgents doesn't fail: this Mac answers no agent any more, whether or not the relay could be told.
func (s *Server) disconnectAgents(ctx context.Context, _ struct{}) (any, error) {
	var result disconnectAgentsResult
	if err := s.Link.Disconnect(ctx); err != nil && !errors.Is(err, relaylink.ErrNotJoined) {
		slog.ErrorContext(ctx, "The relay wasn't told that this Mac left", "err", err)
		result.RelayProblem = s.explain(err)
	}
	return result, nil
}

type listAgentsResult struct {
	Agents []relaylink.Agent `json:"agents"`
}

func (s *Server) listAgents(ctx context.Context, _ struct{}) (any, error) {
	agents, err := s.Link.ListAgents(ctx)
	return listAgentsResult{agents}, err
}

type signOutAgentParameters struct {
	AgentID string `json:"agentID"`
	ETag    string `json:"eTag"`
}

func (s *Server) signOutAgent(ctx context.Context, parameters signOutAgentParameters) (any, error) {
	return nil, s.Link.SignOutAgent(ctx, parameters.AgentID, parameters.ETag)
}

type listAgentActivityParameters struct {
	Limit int `json:"limit"`
}

type listAgentActivityResult struct {
	Activity []store.AgentActivity `json:"activity"`
}

func (s *Server) listAgentActivity(ctx context.Context, parameters listAgentActivityParameters) (any, error) {
	activity, err := s.Gate.ListActivity(ctx, parameters.Limit)
	return listAgentActivityResult{activity}, err
}

type hideFromAgentsParameters struct {
	ConversationIDs []string `json:"conversationIDs"`
	IsHidden        bool     `json:"isHidden"`
}

func (s *Server) hideFromAgents(ctx context.Context, parameters hideFromAgentsParameters) (any, error) {
	return nil, s.Service.SetHiddenFromAgents(ctx, parameters.ConversationIDs, parameters.IsHidden)
}

type showCodesToAgentsParameters struct {
	AreShown bool `json:"areShown"`
}

func (s *Server) showCodesToAgents(_ context.Context, parameters showCodesToAgentsParameters) (any, error) {
	s.Gate.SetCodesShown(parameters.AreShown)
	return nil, nil
}
