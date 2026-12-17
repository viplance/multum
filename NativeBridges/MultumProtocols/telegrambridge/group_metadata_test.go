package telegrambridge

import (
	"github.com/gotd/td/tg"
	"testing"
)

func TestPeerParticipantCount(t *testing.T) {
	channel := &tg.Channel{}
	channel.SetParticipantsCount(120)
	entities := tg.Entities{Chats: map[int64]*tg.Chat{1: {ParticipantsCount: 8}}, Channels: map[int64]*tg.Channel{2: channel}}
	for _, item := range []struct {
		peer tg.PeerClass
		want int
	}{{&tg.PeerChat{ChatID: 1}, 8}, {&tg.PeerChannel{ChannelID: 2}, 120}} {
		count := peerParticipantCount(item.peer, entities)
		if count == nil || *count != item.want {
			t.Fatalf("unexpected count: %v", count)
		}
	}
	if peerParticipantCount(&tg.PeerChannel{ChannelID: 99}, entities) != nil {
		t.Fatal("missing count must stay unknown")
	}
	if peerParticipantCount(&tg.PeerUser{UserID: 1}, entities) != nil {
		t.Fatal("DM must not get a group count")
	}
}
