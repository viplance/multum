package telegrambridge

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/gotd/td/tg"
)

// History and live delivery must retain downloadable media without needing a
// connected downloader (or waiting for the file to finish downloading).
func TestDeferredMediaRetainsDownloadAddress(t *testing.T) {
	client := &TelegramClient{mediaDir: t.TempDir()}
	photo := &tg.MessageMediaPhoto{}
	photo.SetPhoto(&tg.Photo{ID: 1, Sizes: []tg.PhotoSizeClass{&tg.PhotoSize{Type: "x", W: 800, H: 600, Size: 1024}}})
	video := &tg.MessageMediaDocument{}
	video.SetDocument(&tg.Document{ID: 2, MimeType: "video/mp4", Size: 1024})
	video.SetRound(true)
	for _, media := range []tg.MessageMediaClass{photo, video} {
		attachments := client.extractAttachments(context.Background(), "tg-peer:123", 42, media, false)
		if len(attachments) != 1 {
			t.Fatalf("missing media: %+v", attachments)
		}
		attachment := attachments[0]
		if attachment.LocalPath != "" {
			t.Fatalf("history performed a file download: %s", attachment.LocalPath)
		}
		var address tgMediaDescriptor
		if err := json.Unmarshal([]byte(attachment.RemotePayload), &address); err != nil {
			t.Fatal(err)
		}
		if address.ChatRemoteID != "tg-peer:123" || address.MsgID != 42 {
			t.Fatalf("lost download address: %+v", address)
		}
		if media == video && !attachment.IsRoundVideo {
			t.Fatal("lost round-video presentation")
		}
	}
}
