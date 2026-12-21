package telegrambridge

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/gotd/td/tg"
)

func TestRoundVideoUsesTelegramFlagsNotSquareDimensions(t *testing.T) {
	roundAttribute := &tg.DocumentAttributeVideo{W: 240, H: 240}
	roundAttribute.SetRoundMessage(true)
	for _, sample := range []struct {
		name     string
		round    bool
		document *tg.Document
		want     bool
	}{
		{"media round flag", true, &tg.Document{}, true},
		{"video attribute", false, &tg.Document{Attributes: []tg.DocumentAttributeClass{roundAttribute}}, true},
		{"ordinary square video", false, &tg.Document{Attributes: []tg.DocumentAttributeClass{&tg.DocumentAttributeVideo{W: 240, H: 240}}}, false},
		{"ordinary landscape video", false, &tg.Document{Attributes: []tg.DocumentAttributeClass{&tg.DocumentAttributeVideo{W: 1920, H: 1080}}}, false},
		{"missing document", false, nil, false},
	} {
		t.Run(sample.name, func(t *testing.T) {
			if got := isRoundVideoDocument(sample.round, sample.document); got != sample.want {
				t.Fatalf("round video classification: got %v, want %v", got, sample.want)
			}
		})
	}
	raw, err := json.Marshal(attachmentDTO{Filename: "video.mp4", IsRoundVideo: true})
	if err != nil || !strings.Contains(string(raw), `"isRoundVideo":true`) {
		t.Fatal("round-video metadata did not reach the Swift bridge", string(raw), err)
	}
}
