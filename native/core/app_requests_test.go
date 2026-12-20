package core

import (
	"context"
	"fmt"
	"strings"
	"testing"
)

func TestBeginReadLimitAndRelease(t *testing.T) {
	engine := &nativeEngine{}
	ctx := context.Background()
	finishes := make([]func(), 0, maxNativeReads)
	for i := 1; i <= maxNativeReads; i++ {
		input := nativeInput{Session: fmt.Sprintf("sess%d", i), Sequence: 1}
		_, finish, err := engine.beginRead(ctx, input)
		if err != nil {
			t.Fatalf("beginRead %d failed: %v", i, err)
		}
		finishes = append(finishes, finish)
	}
	_, _, err := engine.beginRead(ctx, nativeInput{Session: "extra", Sequence: 1})
	if err == nil || !strings.Contains(err.Error(), "请求较多") {
		t.Fatalf("expected busy error at limit, got %v", err)
	}
	// 释放一个名额后应能继续受理新请求。
	finishes[0]()
	if _, finish, err := engine.beginRead(ctx, nativeInput{Session: "extra", Sequence: 1}); err != nil {
		t.Fatalf("beginRead after release failed: %v", err)
	} else {
		finish()
	}
	for _, finish := range finishes[1:] {
		finish()
	}
	if engine.readCount != 0 {
		t.Fatalf("readCount not released: %d", engine.readCount)
	}
}

func TestBeginReadRejectsStaleSequence(t *testing.T) {
	engine := &nativeEngine{}
	ctx := context.Background()
	if _, finish, err := engine.beginRead(ctx, nativeInput{Session: "sess", Sequence: 5}); err != nil {
		t.Fatalf("beginRead failed: %v", err)
	} else {
		defer finish()
	}
	if _, _, err := engine.beginRead(ctx, nativeInput{Session: "sess", Sequence: 5}); err != context.Canceled {
		t.Fatalf("expected context.Canceled for duplicate sequence, got %v", err)
	}
	if _, _, err := engine.beginRead(ctx, nativeInput{Session: "sess", Sequence: 4}); err != context.Canceled {
		t.Fatalf("expected context.Canceled for stale sequence, got %v", err)
	}
}
