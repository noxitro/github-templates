// settings.gradle.kts から apply(from = "gradle/codeql-build-cache.settings.gradle.kts") で読む
// (github-templates の templates/ から写したもの。直すときは github-templates の側を直す)。
//
// CodeQL は、コンパイラが動くところを見て解析する。コンパイルの結果がビルドキャッシュから復元されると、
// 解析するコードが無くなって失敗するので、CodeQL のビルドではローカルのビルドキャッシュを使わない
// (CodeQL の既定の設定は、Gradle のキャッシュを前の回から復元する)。
if (providers.environmentVariablesPrefixedBy("CODEQL_").get().isNotEmpty()) {
    buildCache {
        local {
            isEnabled = false
        }
    }
}
