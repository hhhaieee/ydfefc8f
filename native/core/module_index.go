package core

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"
)

const (
	moduleIndexFormat  = 1
	moduleIndexBytes   = 1 << 20
	moduleFetchTimeout = 10 * time.Second
)

var (
	moduleIndexAddresses = []string{
		"https://raw.githubusercontent.com/guoapp-modules/index/main/index.json",
		"https://cdn.jsdelivr.net/gh/guoapp-modules/index@main/index.json",
		"https://fastly.jsdelivr.net/gh/guoapp-modules/index@main/index.json",
		"https://testingcf.jsdelivr.net/gh/guoapp-modules/index@main/index.json",
		"https://gh-proxy.org/https://raw.githubusercontent.com/guoapp-modules/index/main/index.json",
		"https://gh-proxy.com/https://raw.githubusercontent.com/guoapp-modules/index/main/index.json",
		"https://edgeone.gh-proxy.org/https://raw.githubusercontent.com/guoapp-modules/index/main/index.json",
		"https://ghfast.top/https://raw.githubusercontent.com/guoapp-modules/index/main/index.json",
	}
	// 「百宝袋」在线仓库：地址由 baibaoRepo() 生成，与写操作共用同一个仓库变量，
	// 迁移仓库时只需注入 BAIBAO_REPO。
	baibaoIndexAddresses = baibaoIndexMirrorAddresses(baibaoRepo())
	moduleFileAddresses = []string{
		"https://raw.githubusercontent.com/%s/%s/%s",
		"https://cdn.jsdelivr.net/gh/%s@%s/%s",
		"https://fastly.jsdelivr.net/gh/%s@%s/%s",
		"https://testingcf.jsdelivr.net/gh/%s@%s/%s",
		"https://gh-proxy.org/https://raw.githubusercontent.com/%s/%s/%s",
		"https://gh-proxy.com/https://raw.githubusercontent.com/%s/%s/%s",
		"https://edgeone.gh-proxy.org/https://raw.githubusercontent.com/%s/%s/%s",
		"https://ghfast.top/https://raw.githubusercontent.com/%s/%s/%s",
	}
	moduleIndexRepo = regexp.MustCompile(`^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$`)
	moduleIndexTag  = regexp.MustCompile(`^v\d+\.\d+\.\d+$`)
	moduleIndexPath = regexp.MustCompile(`^modules/[a-z0-9][a-z0-9_-]*$`)
	moduleIndexHash = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

// baibaoIndexMirrorAddresses 按仓库名生成百宝袋索引的各镜像地址。
// 官方 raw 在前保证权威；jsDelivr 对 @main 分支缓存最久（下架/彻底删除后仍可能返回旧索引，
// 导致「已删除的模块还显示、点安装 404」），因此挪到最后兜底，优先走直通 raw 的 gh-proxy。
func baibaoIndexMirrorAddresses(repo string) []string {
	return []string{
		"https://raw.githubusercontent.com/" + repo + "/main/index.json",
		"https://gh-proxy.com/https://raw.githubusercontent.com/" + repo + "/main/index.json",
		"https://ghfast.top/https://raw.githubusercontent.com/" + repo + "/main/index.json",
		"https://cdn.jsdelivr.net/gh/" + repo + "@main/index.json",
	}
}

type moduleIndexEntry struct {
	ID          string            `json:"id"`
	Name        string            `json:"name"`
	Version     string            `json:"version"`
	Description string            `json:"description"`
	API         int               `json:"api"`
	Adult       bool              `json:"adult"`
	Repo        string            `json:"repo"`
	Tag         string            `json:"tag"`
	// Path 非空表示模块文件存在单仓库的该目录下（如 modules/vipmov），
	// 下载时忽略 Repo/Tag，直接从索引仓库 main 分支的 Path 取文件。为空则走旧 Repo/Tag 逻辑。
	Path        string            `json:"path,omitempty"`
	SHA256      map[string]string `json:"sha256"`
	Bundled     bool              `json:"bundled,omitempty"`
}

func (entry moduleIndexEntry) usable() bool {
	if entry.API != moduleAPIVersion || !moduleIDPattern.MatchString(entry.ID) || strings.TrimSpace(entry.Name) == "" ||
		!moduleIndexRepo.MatchString(entry.Repo) ||
		!moduleIndexHash.MatchString(entry.SHA256[moduleManifest]) || !moduleIndexHash.MatchString(entry.SHA256[moduleEntry]) {
		return false
	}
	if entry.Path != "" {
		// 单仓库模式：path 必须合法；tag 可为空。
		return moduleIndexPath.MatchString(entry.Path)
	}
	// 旧模式：必须有三段式 tag。
	return moduleIndexTag.MatchString(entry.Tag)
}

// dedupeModuleEntries 按 id 去重：同一模块若因历史原因在索引里残留多条（不同版本），
// 只保留版本较新的一条，避免下载时命中旧条目里已失效的校验值。
func dedupeModuleEntries(entries []moduleIndexEntry) []moduleIndexEntry {
	positions := make(map[string]int, len(entries))
	result := make([]moduleIndexEntry, 0, len(entries))
	for _, entry := range entries {
		if position, ok := positions[entry.ID]; ok {
			if newerModuleVersion(entry.Version, result[position].Version) {
				result[position] = entry
			}
			continue
		}
		positions[entry.ID] = len(result)
		result = append(result, entry)
	}
	return result
}

func parseModuleIndex(raw []byte) ([]moduleIndexEntry, error) {
	var index struct {
		Format  int                `json:"format"`
		Modules []moduleIndexEntry `json:"modules"`
	}
	if err := json.Unmarshal(raw, &index); err != nil {
		return nil, errors.New("索引格式无效")
	}
	if index.Format != moduleIndexFormat {
		return nil, fmt.Errorf("索引格式为第 %d 版，请更新应用", index.Format)
	}
	entries := []moduleIndexEntry{}
	for _, entry := range index.Modules {
		if entry.usable() {
			entries = append(entries, entry)
		}
	}
	return dedupeModuleEntries(entries), nil
}

func (engine *nativeEngine) moduleIndex(ctx context.Context) ([]moduleIndexEntry, int, error) {
	var failures []string
	for mirror, address := range moduleIndexAddresses {
		raw, err := engine.fetchModuleResource(ctx, address, moduleIndexBytes)
		if err == nil {
			var entries []moduleIndexEntry
			if entries, err = parseModuleIndex(raw); err == nil {
				return entries, mirror, nil
			}
		}
		failures = append(failures, err.Error())
	}
	return nil, 0, fmt.Errorf("读取模块索引失败：%s", strings.Join(failures, "；"))
}

func (engine *nativeEngine) moduleStore(ctx context.Context) (map[string]any, error) {
	entries, _, err := engine.moduleIndex(ctx)
	bundled := bundledIndexEntries()
	if err != nil && len(bundled) == 0 {
		return nil, err
	}
	items := append(bundled, entries...)
	result := map[string]any{"items": items}
	if err != nil {
		result["warning"] = err.Error()
	}
	return result, nil
}

func (engine *nativeEngine) indexedModulePackage(ctx context.Context, id string, bundled, baibao bool) ([]byte, error) {
	if bundled {
		modules, _ := readBundledModules()
		if modules[id].raw == nil {
			return nil, fmt.Errorf("安装包没有内置 %s", id)
		}
		return zipModuleFiles(modules[id].raw, modules[id].code)
	}
	entries, mirror, err := engine.moduleIndex(ctx)
	if baibao {
		entries, _, mirror, err = engine.baibaoIndex(ctx)
	}
	if err != nil {
		return nil, err
	}
	for _, entry := range entries {
		if entry.ID != id {
			continue
		}
		manifest, err := engine.fetchIndexedFile(ctx, entry, mirror, moduleManifest, moduleManifestBytes)
		if err != nil {
			return nil, moduleFileDownloadError(id, baibao, err)
		}
		code, err := engine.fetchIndexedFile(ctx, entry, mirror, moduleEntry, moduleEntryBytes)
		if err != nil {
			return nil, moduleFileDownloadError(id, baibao, err)
		}
		return zipModuleFiles(manifest, code)
	}
	return nil, fmt.Errorf("模块索引里没有 %s", id)
}

// moduleFileDownloadError 把「索引里有、文件却 404」的常见情况翻译成可操作的提示：
// 多半是模块刚被下架，App 拿到的仍是 CDN 缓存的旧索引。
func moduleFileDownloadError(id string, baibao bool, err error) error {
	if baibao && strings.Contains(err.Error(), "HTTP 404") {
		return fmt.Errorf("模块 %s 可能已下架，请刷新百宝袋索引后重试", id)
	}
	return err
}

func (engine *nativeEngine) fetchIndexedFile(ctx context.Context, entry moduleIndexEntry, mirror int, name string, limit int) ([]byte, error) {
	var failures []string
	for offset := range moduleFileAddresses {
		pattern := moduleFileAddresses[(mirror+offset)%len(moduleFileAddresses)]
		address := ""
		if entry.Path != "" {
			// 单仓库模式：文件在索引仓库 main 分支的 path 目录下。
			address = fmt.Sprintf(pattern, baibaoManageIndexRepo, "main", entry.Path+"/"+name)
		} else {
			address = fmt.Sprintf(pattern, entry.Repo, entry.Tag, name)
		}
		data, err := engine.fetchModuleResource(ctx, address, limit)
		if err == nil {
			sum := sha256.Sum256(data)
			if hex.EncodeToString(sum[:]) == entry.SHA256[name] {
				return data, nil
			}
			err = errors.New("文件校验不符")
		}
		failures = append(failures, err.Error())
	}
	return nil, fmt.Errorf("下载 %s 的 %s 失败：%s", entry.Name, name, strings.Join(failures, "；"))
}

func (engine *nativeEngine) fetchModuleResource(ctx context.Context, address string, limit int) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, moduleFetchTimeout)
	defer cancel()
	return engine.fetchLimited(ctx, address, limit)
}

func zipModuleFiles(manifest, code []byte) ([]byte, error) {
	var buffer bytes.Buffer
	archive := zip.NewWriter(&buffer)
	for _, file := range []struct {
		name string
		data []byte
	}{{moduleManifest, manifest}, {moduleEntry, code}} {
		writer, err := archive.Create(file.name)
		if err != nil {
			return nil, err
		}
		if _, err := writer.Write(file.data); err != nil {
			return nil, err
		}
	}
	if err := archive.Close(); err != nil {
		return nil, err
	}
	return buffer.Bytes(), nil
}

// parseBaibaoIndex 解析百宝袋索引，返回模块条目与全部分类可见性配置。
func parseBaibaoIndex(raw []byte) ([]moduleIndexEntry, moduleVisibility, error) {
	var doc struct {
		Format     int                `json:"format"`
		Visibility moduleVisibility   `json:"visibility"`
		Modules    []moduleIndexEntry `json:"modules"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, moduleVisibility{}, errors.New("索引格式无效")
	}
	if doc.Format != moduleIndexFormat {
		return nil, moduleVisibility{}, fmt.Errorf("索引格式为第 %d 版，请更新应用", doc.Format)
	}
	entries := []moduleIndexEntry{}
	for _, entry := range doc.Modules {
		if entry.usable() {
			entries = append(entries, entry)
		}
	}
	return dedupeModuleEntries(entries), doc.Visibility.normalize(), nil
}

func (engine *nativeEngine) baibaoIndex(ctx context.Context) ([]moduleIndexEntry, moduleVisibility, int, error) {
	var failures []string
	for mirror, address := range baibaoIndexAddresses {
		raw, err := engine.fetchModuleResource(ctx, address, moduleIndexBytes)
		if err == nil {
			var entries []moduleIndexEntry
			var visibility moduleVisibility
			if entries, visibility, err = parseBaibaoIndex(raw); err == nil {
				return entries, visibility, mirror, nil
			}
		}
		failures = append(failures, err.Error())
	}
	return nil, moduleVisibility{}, 0, fmt.Errorf("读取百宝袋仓库失败：%s", strings.Join(failures, "；"))
}

func (engine *nativeEngine) baibaoStore(ctx context.Context) (map[string]any, error) {
	entries, visibility, _, err := engine.baibaoIndex(ctx)
	if err != nil {
		return nil, err
	}
	return map[string]any{
		"items":      entries,
		"visibility": visibility,
	}, nil
}
