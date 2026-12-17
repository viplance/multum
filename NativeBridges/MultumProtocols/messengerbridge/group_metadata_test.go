package messengerbridge

import (
	"go.mau.fi/mautrix-meta/pkg/messagix/table"
	"testing"
)

func TestMemberCountSurvivesPartialThreadUpdates(t *testing.T) {
	s := newTestSession(t, "", &memoryState{})
	s.ingest(&table.LSTable{LSDeleteThenInsertThread: []*table.LSDeleteThenInsertThread{{ThreadKey: 42, MemberCount: 7}}})
	s.ingest(&table.LSTable{LSUpdateOrInsertThread: []*table.LSUpdateOrInsertThread{{ThreadKey: 42, ThreadName: "Updated"}}})
	if s.threads[42].MemberCount != 7 {
		t.Fatal("partial thread update lost member count")
	}
	s.ingest(&table.LSTable{LSAddToMemberCount: []*table.LSAddToMemberCount{{ThreadKey: 42, IncrementCount: -2}}})
	if s.threads[42].MemberCount != 5 {
		t.Fatal("member removal was not applied")
	}
}
