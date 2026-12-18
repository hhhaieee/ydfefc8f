package core

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

// 百宝袋管理：用用户自己的 GitHub Token 通过 GitHub REST API 上传/下架模块。
// 所有请求都带 Bearer Token，Token 只在单次请求内使用，不落盘、不写日志。
const (
	githubAPIBase  = "https://api.github.com"
	githubAPIBytes = 8 << 20
	// 默认百宝袋仓库。编译期可用 -X .../nativeBaibaoRepo 覆盖，便于迁移仓库无需改源码。
	defaultBaibaoRepo = "hhhaieee/l7yw8eyh3"
)

// nativeBaibaoRepo 由构建脚本通过 -ldflags -X 注入，为空时用默认值。
var nativeBaibaoRepo = ""

// baibaoRepo 返回当前生效的百宝袋仓库：优先用注入值，否则用默认值。
func baibaoRepo() string {
	if repo := strings.TrimSpace(nativeBaibaoRepo); repo != "" {
		return repo
	}
	return defaultBaibaoRepo
}

// baibaoManageIndexRepo 是当前生效的百宝袋仓库。
// 保持为包级变量，使下方所有既有引用无需改动。
var baibaoManageIndexRepo = baibaoRepo()

// githubAPIBaseOverride 仅用于单元测试替换 base 地址。
var githubAPIBaseOverride = ""

func githubBase() string {
	if githubAPIBaseOverride != "" {
		return strings.TrimRight(githubAPIBaseOverride, "/")
	}
	return githubAPIBase
}

// githubClient 使用应用配置的代理，但不套用站源浏览器 transport，避免干扰 API 请求。
func (engine *nativeEngine) githubClient() *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
	transport.ResponseHeaderTimeout = 20 * time.Second
	if engine.downloader != nil && engine.downloader.proxyRouter != nil {
		transport.Proxy = engine.downloader.proxyRouter.proxy
	}
	return &http.Client{Transport: transport, Timeout: 90 * time.Second}
}

// githubRequest 发起一次 GitHub API 请求，返回响应体与 HTTP 状态码。
// 非 2xx 不算错误（由调用方按状态码处理），仅网络/编码失败返回 error。
func githubRequest(ctx context.Context, client *http.Client, token, method, endpoint string, payload any) ([]byte, int, error) {
	var body io.Reader
	if payload != nil {
		raw, err := json.Marshal(payload)
		if err != nil {
			return nil, 0, err
		}
		body = strings.NewReader(string(raw))
	}
	address := githubBase() + endpoint
	request, err := http.NewRequestWithContext(ctx, method, address, body)
	if err != nil {
		return nil, 0, err
	}
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("Accept", "application/vnd.github+json")
	request.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	request.Header.Set("User-Agent", "DuanjuClient")
	if payload != nil {
		request.Header.Set("Content-Type", "application/json")
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, 0, err
	}
	defer response.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(response.Body, githubAPIBytes+1))
	if err != nil {
		return nil, response.StatusCode, err
	}
	if len(raw) > githubAPIBytes {
		return nil, response.StatusCode, errors.New("GitHub 返回的数据过大")
	}
	return raw, response.StatusCode, nil
}

func githubStatusError(status int, body []byte) error {
	var parsed struct {
		Message string `json:"message"`
	}
	_ = json.Unmarshal(body, &parsed)
	message := strings.TrimSpace(parsed.Message)
	if message != "" && len(message) > 160 {
		message = message[:160]
	}
	if message == "" {
		message = http.StatusText(status)
	}
	return fmt.Errorf("GitHub API %d：%s", status, message)
}

// normalizeModuleTag 把 manifest 的版本号规范成三段式 tag：vX.Y.Z。
func normalizeModuleTag(version string) (string, bool) {
	parts := strings.Split(strings.TrimSpace(version), ".")
	if len(parts) == 0 || len(parts) > 3 {
		return "", false
	}
	numbers := make([]int, 3)
	for i := 0; i < len(parts); i++ {
		value, err := strconv.Atoi(strings.TrimSpace(parts[i]))
		if err != nil || value < 0 {
			return "", false
		}
		numbers[i] = value
	}
	return fmt.Sprintf("v%d.%d.%d", numbers[0], numbers[1], numbers[2]), true
}

func randomRepoName() string {
	const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
	buffer := make([]byte, 8)
	if _, err := rand.Read(buffer); err != nil {
		return fmt.Sprintf("m%08x", time.Now().UnixNano())
	}
	for i, b := range buffer {
		buffer[i] = alphabet[int(b)%len(alphabet)]
	}
	return string(buffer)
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// moduleVisibility 是百宝袋的全部分类可见性配置，写进 index.json 顶层，对所有用户生效。
// 缺省（旧索引没有该字段）时 Normal/Adult 均视为 true，保持兼容。
type moduleVisibility struct {
	Normal bool `json:"normal"`
	Adult  bool `json:"adult"`
}

// defaultVisibility 返回默认可见性：两类都显示。
func defaultVisibility() moduleVisibility {
	return moduleVisibility{Normal: true, Adult: true}
}

// normalize 补齐旧索引里缺省的可见性字段：都是 false 时视为未配置，回落到默认（都显示）。
func (v moduleVisibility) normalize() moduleVisibility {
	if !v.Normal && !v.Adult {
		return defaultVisibility()
	}
	return v
}

type githubIndexDoc struct {
	Format     int                `json:"format"`
	Visibility moduleVisibility   `json:"visibility,omitempty"`
	Modules    []moduleIndexEntry `json:"modules"`
}

// indexSnapshot 把刚写回的索引打包进管理操作的返回值，让 App 就地刷新界面，
// 不必再去读可能有 CDN 缓存延迟的 raw 索引地址。
func indexSnapshot(index githubIndexDoc) map[string]any {
	modules := index.Modules
	if modules == nil {
		modules = []moduleIndexEntry{}
	}
	return map[string]any{
		"modules":    modules,
		"visibility": index.Visibility,
	}
}

// githubGetIndex 读取索引仓的 index.json，返回解析后的索引与 blob sha（PUT 时需要）。
func githubGetIndex(ctx context.Context, client *http.Client, token, repo string) (githubIndexDoc, string, error) {
	doc := githubIndexDoc{Format: moduleIndexFormat, Modules: []moduleIndexEntry{}}
	body, status, err := githubRequest(ctx, client, token, http.MethodGet,
		"/repos/"+repo+"/contents/index.json", nil)
	if err != nil {
		return doc, "", err
	}
	if status < 200 || status >= 300 {
		return doc, "", githubStatusError(status, body)
	}
	var meta struct {
		Content  string `json:"content"`
		Encoding string `json:"encoding"`
		SHA      string `json:"sha"`
	}
	if err := json.Unmarshal(body, &meta); err != nil {
		return doc, "", errors.New("索引文件响应格式无效")
	}
	raw, err := base64.StdEncoding.DecodeString(strings.ReplaceAll(meta.Content, "\n", ""))
	if err != nil {
		return doc, "", errors.New("索引文件内容无法解码")
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return doc, "", errors.New("索引文件格式无效")
	}
	if doc.Modules == nil {
		doc.Modules = []moduleIndexEntry{}
	}
	// 旧索引没有 visibility 字段时补齐为默认（两类都显示），避免写回时误隐藏。
	doc.Visibility = doc.Visibility.normalize()
	return doc, meta.SHA, nil
}

// githubPutFile 写入（新建或更新）仓库里的一个文件；会先查现有文件的 sha。
func githubPutFile(ctx context.Context, client *http.Client, token, repo, filePath, branch string, content []byte) error {
	metaBody, status, err := githubRequest(ctx, client, token, http.MethodGet,
		"/repos/"+repo+"/contents/"+filePath, nil)
	if err != nil {
		return err
	}
	existingSHA := ""
	if status == http.StatusOK {
		var meta struct {
			SHA string `json:"sha"`
		}
		if json.Unmarshal(metaBody, &meta) == nil {
			existingSHA = meta.SHA
		}
	} else if status != http.StatusNotFound {
		return githubStatusError(status, metaBody)
	}
	payload := map[string]any{
		"message": "manage module",
		"content": base64.StdEncoding.EncodeToString(content),
		"branch":  branch,
	}
	if existingSHA != "" {
		payload["sha"] = existingSHA
	}
	body, status, err := githubRequest(ctx, client, token, http.MethodPut,
		"/repos/"+repo+"/contents/"+filePath, payload)
	if err != nil {
		return err
	}
	if status < 200 || status >= 300 {
		return githubStatusError(status, body)
	}
	return nil
}

// githubDefaultBranch 读取仓库默认分支名。
func githubDefaultBranch(ctx context.Context, client *http.Client, token, repo string) (string, error) {
	body, status, err := githubRequest(ctx, client, token, http.MethodGet, "/repos/"+repo, nil)
	if err != nil {
		return "", err
	}
	if status < 200 || status >= 300 {
		return "", githubStatusError(status, body)
	}
	var info struct {
		DefaultBranch string `json:"default_branch"`
	}
	if json.Unmarshal(body, &info) != nil || info.DefaultBranch == "" {
		return "main", nil
	}
	return info.DefaultBranch, nil
}

// githubDeleteFile 从仓库删除一个文件。先查 SHA，404 视为已删（幂等）。
func githubDeleteFile(ctx context.Context, client *http.Client, token, repo, filePath, branch string) error {
	metaBody, status, err := githubRequest(ctx, client, token, http.MethodGet,
		"/repos/"+repo+"/contents/"+filePath, nil)
	if err != nil {
		return err
	}
	if status == http.StatusNotFound {
		return nil
	}
	if status < 200 || status >= 300 {
		return githubStatusError(status, metaBody)
	}
	var meta struct {
		SHA string `json:"sha"`
	}
	if json.Unmarshal(metaBody, &meta) == nil && meta.SHA != "" {
		body, status, err := githubRequest(ctx, client, token, http.MethodDelete,
			"/repos/"+repo+"/contents/"+filePath, map[string]any{
				"message": "manage module delete",
				"sha":     meta.SHA,
				"branch":  branch,
			})
		if err != nil {
			return err
		}
		if status < 200 || status >= 300 && status != http.StatusNotFound {
			return githubStatusError(status, body)
		}
	}
	return nil
}

// manageVerifyToken 验证 Token 是否有效，并返回登录名。
func (engine *nativeEngine) manageVerifyToken(ctx context.Context, token string) (map[string]any, error) {
	if strings.TrimSpace(token) == "" {
		return nil, errors.New("请先填写 GitHub Token")
	}
	client := engine.githubClient()
	body, status, err := githubRequest(ctx, client, token, http.MethodGet, "/user", nil)
	if err != nil {
		return nil, errors.New("无法连接 GitHub，请检查网络或代理")
	}
	if status < 200 || status >= 300 {
		if status == http.StatusUnauthorized || status == http.StatusForbidden {
			return nil, errors.New("Token 无效或权限不足，需要勾选 repo 权限")
		}
		return nil, githubStatusError(status, body)
	}
	var user struct {
		Login string `json:"login"`
	}
	if json.Unmarshal(body, &user) != nil || strings.TrimSpace(user.Login) == "" {
		return nil, errors.New("无法读取 GitHub 账号信息")
	}

	// Token 有效还不够：必须确认它对百宝袋仓库有写权限，否则用户进到管理界面后
	// 上传/下架才会失败。GitHub 的 /repos/{owner}/{repo} 返回 permissions.push，
	// 对 classic 与 fine-grained token 都可靠。
	repoBody, repoStatus, repoErr := githubRequest(ctx, client, token, http.MethodGet, "/repos/"+baibaoManageIndexRepo, nil)
	if repoErr != nil {
		return nil, errors.New("无法确认仓库权限，请检查网络或代理")
	}
	if repoStatus == http.StatusNotFound || repoStatus == http.StatusForbidden {
		return nil, fmt.Errorf("Token 无权访问模块仓库 %s，请确认仓库存在并使用有 repo 权限的 Token", baibaoManageIndexRepo)
	}
	if repoStatus < 200 || repoStatus >= 300 {
		return nil, githubStatusError(repoStatus, repoBody)
	}
	var repoInfo struct {
		Permissions struct {
			Push bool `json:"push"`
		} `json:"permissions"`
	}
	if json.Unmarshal(repoBody, &repoInfo) != nil || !repoInfo.Permissions.Push {
		return nil, fmt.Errorf("Token 对模块仓库 %s 没有写权限，请在生成 Token 时勾选 repo 权限", baibaoManageIndexRepo)
	}
	return map[string]any{"login": user.Login}, nil
}

type manageManifest struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Version     string `json:"version"`
	Description string `json:"description"`
	API         int    `json:"api"`
	Adult       bool   `json:"adult"`
}

// manageUploadModule 从用户选择的 zip 里读取模块，推送到 GitHub 并追加索引记录。
func (engine *nativeEngine) manageUploadModule(ctx context.Context, token, file string) (map[string]any, error) {
	if strings.TrimSpace(token) == "" {
		return nil, errors.New("请先填写 GitHub Token")
	}
	raw, err := readModulePackage(file)
	if err != nil {
		return nil, err
	}
	manifestBytes, codeBytes, err := modulePackageFiles(raw)
	if err != nil {
		return nil, err
	}
	return engine.uploadModuleBytes(ctx, token, manifestBytes, codeBytes)
}

// manageUploadInstalledModule 把本机已安装的模块直接上传到百宝袋仓库。
// 从 dataDir/modules/{id}/ 读取 manifest.json 与 main.js，复用与 zip 上传相同的校验与推送逻辑。
func (engine *nativeEngine) manageUploadInstalledModule(ctx context.Context, token, id string) (map[string]any, error) {
	if strings.TrimSpace(token) == "" {
		return nil, errors.New("请先填写 GitHub Token")
	}
	if !moduleIDPattern.MatchString(id) {
		return nil, errors.New("模块 id 格式无效")
	}
	if engine.downloader == nil {
		return nil, errors.New("模块目录尚未就绪")
	}
	dir := filepath.Join(engine.downloader.moduleRoot(), id)
	manifestBytes, err := os.ReadFile(filepath.Join(dir, moduleManifest))
	if err != nil {
		return nil, fmt.Errorf("找不到已安装模块的 %s：%s", moduleManifest, id)
	}
	codeBytes, err := os.ReadFile(filepath.Join(dir, moduleEntry))
	if err != nil {
		return nil, fmt.Errorf("找不到已安装模块的 %s：%s", moduleEntry, id)
	}
	return engine.uploadModuleBytes(ctx, token, manifestBytes, codeBytes)
}

// findModuleVersion 返回索引里同 id + 同版本条目的下标，不存在返回 -1。
func findModuleVersion(entries []moduleIndexEntry, id, version string) int {
	for i := range entries {
		if entries[i].ID == id && entries[i].Version == version {
			return i
		}
	}
	return -1
}

// sameModuleHashes 判断两次上传的文件内容（sha256）是否完全一致。
func sameModuleHashes(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for name, sum := range a {
		if b[name] != sum {
			return false
		}
	}
	return true
}

// uploadModuleBytes 是上传的公共实现：校验 manifest、校验 Token、把两个文件推送到单仓库并追加索引。
// 入参是 manifest.json 与 main.js 的原始字节，来源可以是 zip，也可以是本机已安装模块目录。
// 同 id + 同版本且内容一致时不重复写入；同版本内容有变则原地替换该条索引，避免 index.json 累积冗余记录。
func (engine *nativeEngine) uploadModuleBytes(ctx context.Context, token string, manifestBytes, codeBytes []byte) (map[string]any, error) {
	var manifest manageManifest
	if err := json.Unmarshal(manifestBytes, &manifest); err != nil {
		return nil, errors.New("manifest.json 格式无效")
	}
	if !moduleIDPattern.MatchString(manifest.ID) {
		return nil, errors.New("模块 id 格式无效（只可用小写字母、数字、下划线、连字符）")
	}
	if manifest.API != moduleAPIVersion {
		return nil, fmt.Errorf("模块 api 版本应为 %d", moduleAPIVersion)
	}
	// 单仓库模式不再打 git tag，但仍校验版本号为 X.Y.Z 格式。
	if _, ok := normalizeModuleTag(manifest.Version); !ok {
		return nil, errors.New("版本号格式无效，应为 X.Y.Z（如 1.0.0）")
	}

	client := engine.githubClient()

	// 先确认 Token 能拿到登录名（顺带校验权限）。
	userBody, status, err := githubRequest(ctx, client, token, http.MethodGet, "/user", nil)
	if err != nil {
		return nil, errors.New("无法连接 GitHub，请检查网络或代理")
	}
	if status == http.StatusUnauthorized || status == http.StatusForbidden {
		return nil, errors.New("Token 无效或权限不足，需要勾选 repo 权限")
	}
	if status < 200 || status >= 300 {
		return nil, githubStatusError(status, userBody)
	}
	var user struct {
		Login string `json:"login"`
	}
	if json.Unmarshal(userBody, &user) != nil || strings.TrimSpace(user.Login) == "" {
		return nil, errors.New("无法读取 GitHub 账号信息")
	}

	// 单仓库模式：所有模块文件集中放在索引仓库的 modules/{id}/ 目录下，
	// 不再为每个模块创建独立仓库、也不再打 tag，从根上避免死链与 tag 正则问题。
	index, indexSHA, err := githubGetIndex(ctx, client, token, baibaoManageIndexRepo)
	if err != nil {
		return nil, err
	}
	modulePath := "modules/" + manifest.ID
	branch := "main"
	// 构造新校验值，用于与已有记录比对。
	newHashes := map[string]string{
		moduleManifest: sha256Hex(manifestBytes),
		moduleEntry:    sha256Hex(codeBytes),
	}
	found := findModuleVersion(index.Modules, manifest.ID, manifest.Version)
	if found >= 0 && sameModuleHashes(index.Modules[found].SHA256, newHashes) {
		// 内容完全一致：文件与索引都不必重写，直接返回当前快照并标记 duplicate。
		result := map[string]any{
			"id":        manifest.ID,
			"name":      strings.TrimSpace(manifest.Name),
			"version":   manifest.Version,
			"path":      modulePath,
			"repo":      baibaoManageIndexRepo,
			"created":   false,
			"duplicate": true,
		}
		for key, value := range indexSnapshot(index) {
			result[key] = value
		}
		return result, nil
	}
	if err := githubPutFile(ctx, client, token, baibaoManageIndexRepo, modulePath+"/"+moduleManifest, branch, manifestBytes); err != nil {
		return nil, fmt.Errorf("上传 manifest.json 失败：%w", err)
	}
	if err := githubPutFile(ctx, client, token, baibaoManageIndexRepo, modulePath+"/"+moduleEntry, branch, codeBytes); err != nil {
		return nil, fmt.Errorf("上传 main.js 失败：%w", err)
	}

	// 索引记录：同 id + 同版本原地替换，不同版本才追加，避免 index.json 累积冗余记录。
	// Repo 仍填索引仓库以保持字段完整，Path 指向模块目录；Tag 留空由 path 模式标识。
	entry := moduleIndexEntry{
		ID:          manifest.ID,
		Name:        strings.TrimSpace(manifest.Name),
		Version:     manifest.Version,
		Description: manifest.Description,
		API:         manifest.API,
		Adult:       manifest.Adult,
		Repo:        baibaoManageIndexRepo,
		Path:        modulePath,
		SHA256:      newHashes,
	}
	if !entry.usable() {
		return nil, errors.New("模块信息不完整，无法写入索引")
	}
	// 单仓库模式下同一模块的文件目录固定为 modules/{id}，旧版本条目指向的文件已被覆盖，
	// 旧校验值会永久失效。因此上传（含同版本修改）时要移除同 id 的所有旧条目，只保留新条目。
	kept := make([]moduleIndexEntry, 0, len(index.Modules)+1)
	for _, item := range index.Modules {
		if item.ID != manifest.ID {
			kept = append(kept, item)
		}
	}
	index.Modules = append(kept, entry)
	indexRaw, err := json.MarshalIndent(index, "", "  ")
	if err != nil {
		return nil, errors.New("生成索引文件失败")
	}
	if err := githubPutFile(ctx, client, token, baibaoManageIndexRepo, "index.json", "main", indexRaw); err != nil {
		return nil, fmt.Errorf("更新索引失败：%w", err)
	}
	_ = indexSHA // 由 githubPutFile 内部读取最新 sha，避免并发冲突。

	result := map[string]any{
		"id":        entry.ID,
		"name":      entry.Name,
		"version":   entry.Version,
		"path":      modulePath,
		"repo":      baibaoManageIndexRepo,
		"created":   found < 0,
		"duplicate": false,
	}
	for key, value := range indexSnapshot(index) {
		result[key] = value
	}
	return result, nil
}

// manageSetVisibility 设置百宝袋全部分类的可见性（对所有用户生效）。
// normal/adult 分别控制普通/限制级模块是否出现在百宝袋；至少一个为 true。
func (engine *nativeEngine) manageSetVisibility(ctx context.Context, token string, normal, adult bool) (map[string]any, error) {
	if strings.TrimSpace(token) == "" {
		return nil, errors.New("请先填写 GitHub Token")
	}
	if !normal && !adult {
		return nil, errors.New("普通与限制至少要保留一类可见")
	}
	client := engine.githubClient()
	index, _, err := githubGetIndex(ctx, client, token, baibaoManageIndexRepo)
	if err != nil {
		return nil, err
	}
	index.Visibility = moduleVisibility{Normal: normal, Adult: adult}
	indexRaw, err := json.MarshalIndent(index, "", "  ")
	if err != nil {
		return nil, errors.New("生成索引文件失败")
	}
	if err := githubPutFile(ctx, client, token, baibaoManageIndexRepo, "index.json", "main", indexRaw); err != nil {
		return nil, fmt.Errorf("更新索引失败：%w", err)
	}
	result := map[string]any{"normal": normal, "adult": adult}
	for key, value := range indexSnapshot(index) {
		result[key] = value
	}
	return result, nil
}

// manageRemoveModule 从索引里下架一个模块的所有版本（不删除仓库）。
func (engine *nativeEngine) manageRemoveModule(ctx context.Context, token, id string) (map[string]any, error) {
	if strings.TrimSpace(token) == "" {
		return nil, errors.New("请先填写 GitHub Token")
	}
	if !moduleIDPattern.MatchString(id) {
		return nil, errors.New("模块 id 格式无效")
	}
	client := engine.githubClient()
	index, _, err := githubGetIndex(ctx, client, token, baibaoManageIndexRepo)
	if err != nil {
		return nil, err
	}
	kept := make([]moduleIndexEntry, 0, len(index.Modules))
	for _, entry := range index.Modules {
		if entry.ID != id {
			kept = append(kept, entry)
		}
	}
	removed := len(index.Modules) - len(kept)
	if removed == 0 {
		return nil, fmt.Errorf("索引里没有模块 %s", id)
	}
	index.Modules = kept
	indexRaw, err := json.MarshalIndent(index, "", "  ")
	if err != nil {
		return nil, errors.New("生成索引文件失败")
	}
	if err := githubPutFile(ctx, client, token, baibaoManageIndexRepo, "index.json", "main", indexRaw); err != nil {
		return nil, fmt.Errorf("更新索引失败：%w", err)
	}
	result := map[string]any{"id": id, "removed": removed}
	for key, value := range indexSnapshot(index) {
		result[key] = value
	}
	return result, nil
}

// manageDeleteModuleRepo 彻底删除模块：删除单仓库 modules/{id}/ 目录下的
// manifest.json 与 main.js，再把模块从索引里下架。不再删除任何仓库，
// 因此不再需要 delete_repo 权限，也从根本上避免了死链问题。
// 兼容旧条目：若索引里该 id 仍是独立仓库模式，则删除其仓库根目录的两个文件
// （不删仓库本身）。调用方 UI 必须二次确认。
func (engine *nativeEngine) manageDeleteModuleRepo(ctx context.Context, token, id string) (map[string]any, error) {
	if strings.TrimSpace(token) == "" {
		return nil, errors.New("请先填写 GitHub Token")
	}
	if !moduleIDPattern.MatchString(id) {
		return nil, errors.New("模块 id 格式无效")
	}
	client := engine.githubClient()
	index, _, err := githubGetIndex(ctx, client, token, baibaoManageIndexRepo)
	if err != nil {
		return nil, err
	}
	// 收集要删除的文件（repo + path），去重；同时从索引移除该 id 的所有版本。
	type fileTarget struct{ repo, file string }
	targets := make([]fileTarget, 0, 8)
	seen := map[string]bool{}
	add := func(repo, file string) {
		key := repo + "|" + file
		if moduleIndexRepo.MatchString(repo) && !seen[key] {
			seen[key] = true
			targets = append(targets, fileTarget{repo, file})
		}
	}
	kept := make([]moduleIndexEntry, 0, len(index.Modules))
	for _, entry := range index.Modules {
		if entry.ID == id {
			if entry.Path != "" {
				add(baibaoManageIndexRepo, entry.Path+"/"+moduleManifest)
				add(baibaoManageIndexRepo, entry.Path+"/"+moduleEntry)
			} else {
				add(entry.Repo, moduleManifest)
				add(entry.Repo, moduleEntry)
			}
			continue
		}
		kept = append(kept, entry)
	}
	removed := len(index.Modules) - len(kept)
	if removed == 0 {
		return nil, fmt.Errorf("索引里没有模块 %s", id)
	}
	deletedFiles := make([]string, 0, len(targets))
	for _, target := range targets {
		if err := githubDeleteFile(ctx, client, token, target.repo, target.file, "main"); err != nil {
			return nil, fmt.Errorf("删除文件 %s/%s 失败：%w", target.repo, target.file, err)
		}
		deletedFiles = append(deletedFiles, target.repo+"/"+target.file)
	}
	index.Modules = kept
	indexRaw, err := json.MarshalIndent(index, "", "  ")
	if err != nil {
		return nil, errors.New("生成索引文件失败")
	}
	if err := githubPutFile(ctx, client, token, baibaoManageIndexRepo, "index.json", "main", indexRaw); err != nil {
		return nil, fmt.Errorf("更新索引失败：%w", err)
	}
	result := map[string]any{"id": id, "removed": removed, "deletedFiles": deletedFiles}
	for key, value := range indexSnapshot(index) {
		result[key] = value
	}
	return result, nil
}

// githubGetRepoFile 通过 GitHub API 读取百宝袋仓库里的单个文件；文件不存在返回 found=false。
func (engine *nativeEngine) githubGetRepoFile(ctx context.Context, client *http.Client, token, filePath string) ([]byte, bool, error) {
	body, status, err := githubRequest(ctx, client, token, http.MethodGet,
		"/repos/"+baibaoManageIndexRepo+"/contents/"+filePath, nil)
	if err != nil {
		return nil, false, errors.New("无法连接 GitHub，请检查网络或代理")
	}
	if status == http.StatusNotFound {
		return nil, false, nil
	}
	if status < 200 || status >= 300 {
		return nil, false, githubStatusError(status, body)
	}
	var meta struct {
		Content  string `json:"content"`
		Encoding string `json:"encoding"`
	}
	if err := json.Unmarshal(body, &meta); err != nil {
		return nil, false, errors.New("文件响应格式无效")
	}
	raw, err := base64.StdEncoding.DecodeString(strings.ReplaceAll(meta.Content, "\n", ""))
	if err != nil {
		return nil, false, errors.New("文件内容无法解码")
	}
	return raw, true, nil
}

// removedModuleSummary 是已下架模块的摘要：仓库 modules/{id}/ 文件还在，但索引里已没有该 id。
type removedModuleSummary struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Version     string `json:"version"`
	Description string `json:"description,omitempty"`
	Adult       bool   `json:"adult"`
}

// manageListRemovedModules 列出已下架模块：扫描索引仓库 modules/ 目录，
// 找出有 manifest.json 但当前索引里没有的模块，供管理页一键恢复上架。
func (engine *nativeEngine) manageListRemovedModules(ctx context.Context, token string) (map[string]any, error) {
	token = strings.TrimSpace(token)
	if token == "" {
		return nil, errors.New("请先填写 GitHub Token")
	}
	client := engine.githubClient()
	index, _, err := githubGetIndex(ctx, client, token, baibaoManageIndexRepo)
	if err != nil {
		return nil, err
	}
	listed := make(map[string]bool, len(index.Modules))
	for _, entry := range index.Modules {
		listed[entry.ID] = true
	}
	body, status, err := githubRequest(ctx, client, token, http.MethodGet,
		"/repos/"+baibaoManageIndexRepo+"/contents/modules", nil)
	if err != nil {
		return nil, errors.New("无法连接 GitHub，请检查网络或代理")
	}
	items := []removedModuleSummary{}
	if status == http.StatusNotFound {
		return map[string]any{"items": items}, nil
	}
	if status < 200 || status >= 300 {
		return nil, githubStatusError(status, body)
	}
	var entries []struct {
		Name string `json:"name"`
		Type string `json:"type"`
	}
	if err := json.Unmarshal(body, &entries); err != nil {
		return nil, errors.New("模块目录响应格式无效")
	}
	for _, entry := range entries {
		// 只列出目录；已在索引中的模块不算已下架，无需读取 manifest。
		if entry.Type != "dir" || !moduleIDPattern.MatchString(entry.Name) || listed[entry.Name] {
			continue
		}
		manifestBytes, found, err := engine.githubGetRepoFile(ctx, client, token,
			"modules/"+entry.Name+"/"+moduleManifest)
		if err != nil || !found {
			continue
		}
		var manifest manageManifest
		if json.Unmarshal(manifestBytes, &manifest) != nil || manifest.ID != entry.Name {
			continue
		}
		items = append(items, removedModuleSummary{
			ID:          manifest.ID,
			Name:        strings.TrimSpace(manifest.Name),
			Version:     manifest.Version,
			Description: strings.TrimSpace(manifest.Description),
			Adult:       manifest.Adult,
		})
	}
	sort.Slice(items, func(i, j int) bool { return items[i].ID < items[j].ID })
	return map[string]any{"items": items}, nil
}

// manageRestoreModule 把已下架模块重新上架：下架只改索引、不删文件，
// 这里从仓库 modules/{id}/ 读回 manifest.json 与 main.js，重新计算校验值写回索引。
func (engine *nativeEngine) manageRestoreModule(ctx context.Context, token, id string) (map[string]any, error) {
	token = strings.TrimSpace(token)
	if token == "" {
		return nil, errors.New("请先填写 GitHub Token")
	}
	if !moduleIDPattern.MatchString(id) {
		return nil, errors.New("模块 id 格式无效")
	}
	client := engine.githubClient()
	modulePath := "modules/" + id
	manifestBytes, found, err := engine.githubGetRepoFile(ctx, client, token, modulePath+"/"+moduleManifest)
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, fmt.Errorf("仓库里找不到模块 %s 的文件，可能已彻底删除，请重新上传", id)
	}
	codeBytes, found, err := engine.githubGetRepoFile(ctx, client, token, modulePath+"/"+moduleEntry)
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, fmt.Errorf("仓库里缺少模块 %s 的 %s，请重新上传", id, moduleEntry)
	}
	var manifest manageManifest
	if err := json.Unmarshal(manifestBytes, &manifest); err != nil {
		return nil, errors.New("manifest.json 格式无效")
	}
	if manifest.ID != id {
		return nil, fmt.Errorf("manifest 的 id（%s）与目录不一致，无法恢复上架", manifest.ID)
	}
	if manifest.API != moduleAPIVersion {
		return nil, fmt.Errorf("模块 api 版本应为 %d", moduleAPIVersion)
	}
	if _, ok := normalizeModuleTag(manifest.Version); !ok {
		return nil, errors.New("版本号格式无效，应为 X.Y.Z（如 1.0.0）")
	}
	index, _, err := githubGetIndex(ctx, client, token, baibaoManageIndexRepo)
	if err != nil {
		return nil, err
	}
	entry := moduleIndexEntry{
		ID:          manifest.ID,
		Name:        strings.TrimSpace(manifest.Name),
		Version:     manifest.Version,
		Description: manifest.Description,
		API:         manifest.API,
		Adult:       manifest.Adult,
		Repo:        baibaoManageIndexRepo,
		Path:        modulePath,
		SHA256: map[string]string{
			moduleManifest: sha256Hex(manifestBytes),
			moduleEntry:    sha256Hex(codeBytes),
		},
	}
	if !entry.usable() {
		return nil, errors.New("模块信息不完整，无法恢复上架")
	}
	kept := make([]moduleIndexEntry, 0, len(index.Modules)+1)
	for _, item := range index.Modules {
		if item.ID != id {
			kept = append(kept, item)
		}
	}
	index.Modules = append(kept, entry)
	indexRaw, err := json.MarshalIndent(index, "", "  ")
	if err != nil {
		return nil, errors.New("生成索引文件失败")
	}
	if err := githubPutFile(ctx, client, token, baibaoManageIndexRepo, "index.json", "main", indexRaw); err != nil {
		return nil, fmt.Errorf("更新索引失败：%w", err)
	}
	result := map[string]any{
		"id":      entry.ID,
		"name":    entry.Name,
		"version": entry.Version,
		"path":    modulePath,
	}
	for key, value := range indexSnapshot(index) {
		result[key] = value
	}
	return result, nil
}
