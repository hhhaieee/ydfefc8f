package core

import "testing"

func TestModuleUpgradeDropsStaleCatalogCache(t *testing.T) {
	id := "catalogversiontest"
	descriptor := SourceDescriptor{ID: id, Version: "1.0.1"}
	Register(descriptor, func(Host) Provider { return &registryTestProvider{descriptor: descriptor} })
	t.Cleanup(func() { Unregister(id) })

	engine := &nativeEngine{downloader: &Downloader{}, cacheDirectory: t.TempDir()}
	old := LibraryDrama{ID: id + ":brg-009", Source: id, SourceID: "brg-009", Title: "旧版番号条目"}
	engine.catalogs = map[string][]LibraryDrama{
		id:            {old},
		id + "|latest": {old},
		"other":       {{ID: "other:1", Source: "other", SourceID: "1"}},
	}
	engine.catalogStates = map[string]nativeCatalogState{
		id:             {Page: 3, HasMore: true},
		id + "|latest": {Page: 2},
		"other":        {Page: 1},
	}
	engine.recommendations = map[string]nativeRecommendationState{
		id + "|recommendation:home_feed": {Page: 2},
	}

	// 升级前旧缓存没有版本记录，首次访问应清掉该源的旧条目，不动其他源。
	cached := engine.nativeCached(id)
	if len(cached.Items) != 0 {
		t.Fatalf("升级后仍返回旧缓存 %d 条", len(cached.Items))
	}
	if _, ok := engine.catalogs[id+"|latest"]; ok {
		t.Fatal("分类缓存未清理")
	}
	if _, ok := engine.catalogStates[id]; ok {
		t.Fatal("目录状态未清理")
	}
	if _, ok := engine.recommendations[id+"|recommendation:home_feed"]; ok {
		t.Fatal("推荐状态未清理")
	}
	if len(engine.catalogs["other"]) != 1 || engine.catalogStates["other"].Page != 1 {
		t.Fatal("误清了其他源缓存")
	}
	if engine.catalogVersions[id] != "1.0.1" {
		t.Fatalf("版本未记录：%q", engine.catalogVersions[id])
	}

	// 同一模块版本的新缓存应保留。
	engine.catalogs[id] = []LibraryDrama{{ID: id + ":123", Source: id, SourceID: "123", Title: "解说"}}
	engine.dropStaleCatalog(id)
	if len(engine.catalogs[id]) != 1 {
		t.Fatal("同版本缓存被清掉")
	}

	// 模块升级后旧条目再次被清掉。
	next := SourceDescriptor{ID: id, Version: "1.0.2"}
	Replace(next, func(Host) Provider { return &registryTestProvider{descriptor: next} })
	engine.dropStaleCatalog(id)
	if len(engine.catalogs[id]) != 0 {
		t.Fatal("模块升级后旧缓存未清理")
	}
	if engine.catalogVersions[id] != "1.0.2" {
		t.Fatalf("升级后版本未更新：%q", engine.catalogVersions[id])
	}
}

func TestSaveCatalogCacheRecordsModuleVersion(t *testing.T) {
	id := "catalogversionsave"
	descriptor := SourceDescriptor{ID: id, Version: "2.0.0"}
	Register(descriptor, func(Host) Provider { return &registryTestProvider{descriptor: descriptor} })
	t.Cleanup(func() { Unregister(id) })

	engine := &nativeEngine{
		downloader: &Downloader{}, cacheDirectory: t.TempDir(),
		catalogs:      map[string][]LibraryDrama{},
		catalogStates: map[string]nativeCatalogState{},
	}
	item := LibraryDrama{ID: id + ":9", Source: id, SourceID: "9", Title: "解说"}
	result := nativeCatalogResult{Items: []LibraryDrama{item}, Page: 1, HasMore: true}
	if err := engine.saveCatalogCache(id+"|latest", &result); err != nil {
		t.Fatal(err)
	}
	if engine.catalogVersions[id] != "2.0.0" {
		t.Fatalf("保存目录时未记录模块版本：%q", engine.catalogVersions[id])
	}
}
