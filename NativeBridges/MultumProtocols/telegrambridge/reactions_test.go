package telegrambridge

import (
	"context"
	"encoding/json"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/gotd/td/bin"
	"github.com/gotd/td/telegram"
	"github.com/gotd/td/tg"
)

type reactionRecorder struct {
	TelegramEventHandler
	chatID    string
	messageID string
	snapshots [][]reactionDTO
}

func (r *reactionRecorder) OnMessageReactionsJSON(accountID, chatID, messageID, payload string) {
	var reactions []reactionDTO
	if err := json.Unmarshal([]byte(payload), &reactions); err != nil {
		panic(err)
	}
	r.chatID, r.messageID = chatID, messageID
	r.snapshots = append(r.snapshots, reactions)
}

func TestRefreshReactionsDeliversChangedAndRemovedOwnReaction(t *testing.T) {
	recorder := &reactionRecorder{}
	client, err := NewClient("account", 1, "hash", filepath.Join(t.TempDir(), "session"), "", recorder)
	if err != nil {
		t.Fatal(err)
	}
	client.runCtx = context.Background()
	client.peers["tg-peer:42"] = &tg.InputPeerUser{UserID: 42, AccessHash: 123}
	var results []tg.ReactionCount
	client.client = telegram.NewClient(1, "hash", telegram.Options{
		Middlewares: []telegram.Middleware{telegram.MiddlewareFunc(func(next tg.Invoker) telegram.InvokeFunc {
			return func(ctx context.Context, input bin.Encoder, output bin.Decoder) error {
				request, ok := input.(*tg.MessagesGetMessagesReactionsRequest)
				if !ok || !reflect.DeepEqual(request.ID, []int{77}) {
					t.Fatalf("unexpected reaction request: %#v", input)
				}
				if peer, ok := request.Peer.(*tg.InputPeerUser); !ok || peer.UserID != 42 {
					t.Fatalf("wrong peer: %#v", request.Peer)
				}
				output.(*tg.UpdatesBox).Updates = &tg.Updates{Updates: []tg.UpdateClass{
					&tg.UpdateMessageReactions{Peer: &tg.PeerUser{UserID: 42}, MsgID: 77,
						Reactions: tg.MessageReactions{Results: results}},
				}}
				return nil
			}
		})},
	})

	// No push event: each RPC response must reach the same Swift callback as a
	// live update, including the empty snapshot after the last reaction is removed.
	for _, emoji := range []string{"👀", "❤", ""} {
		results = nil
		if emoji != "" {
			count := tg.ReactionCount{Reaction: &tg.ReactionEmoji{Emoticon: emoji}, Count: 1}
			count.SetChosenOrder(0)
			results = []tg.ReactionCount{count}
		}
		if err := client.RefreshReactions("tg-peer:42", "[77,77,0,-1]"); err != nil {
			t.Fatal(err)
		}
	}
	if recorder.chatID != "tg-peer:42" || recorder.messageID != "tg-77" || len(recorder.snapshots) != 3 {
		t.Fatalf("missing or misrouted snapshots: %+v", recorder)
	}
	for index, emoji := range []string{"👀", "❤"} {
		snapshot := recorder.snapshots[index]
		if len(snapshot) != 1 || snapshot[0].Emoji != emoji || !snapshot[0].IsFromMe {
			t.Fatalf("own reaction was not replaced: %+v", snapshot)
		}
	}
	if len(recorder.snapshots[2]) != 0 {
		t.Fatal("removing the final reaction must deliver an empty snapshot")
	}
}

func TestRefreshReactionsRejectsInvalidRequests(t *testing.T) {
	client := &TelegramClient{}
	if err := client.RefreshReactions("tg-peer:42", "invalid"); err == nil {
		t.Fatal("invalid JSON was accepted")
	}
	if err := client.RefreshReactions("tg-peer:42", "[0,-1]"); err != nil {
		t.Fatal("an empty request should not need a connection")
	}
	if err := client.RefreshReactions("tg-peer:42", "[77]"); err == nil {
		t.Fatal("a stopped session was accepted")
	}
	client.runCtx = context.Background()
	if err := client.RefreshReactions("tg-peer:42", "[77]"); err == nil {
		t.Fatal("an unknown peer should fail without a network request")
	}
}
