package core

import "testing"

func TestRecommendationSeenWindowHongguo(t *testing.T) {
	if got := recommendationSeenWindow("hongguo"); got != 300 {
		t.Fatalf("红果 seen 窗口应为 300，实际 %d", got)
	}
}

func TestRecommendationSeenWindowOtherSourcesUnchanged(t *testing.T) {
	for _, source := range []string{"javdb", "missav", "bilixishuo", "twstory", ""} {
		if got := recommendationSeenWindow(source); got != 540 {
			t.Fatalf("非红果源 %q 的 seen 窗口应保持 540，实际 %d", source, got)
		}
	}
}
