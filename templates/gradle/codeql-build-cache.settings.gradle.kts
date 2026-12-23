// settings.gradle.kts から apply(from = "gradle/codeql-build-cache.settings.gradle.kts") で読む
// (github-templates の templates/ から写したもの。直すときは github-templates の側を直す)。
//
// CodeQL は、コンパイラが動くところを見て Kotlin を解析する。コンパイルの結果がビルドキャッシュから復元されると、
// 解析するコードが無くて失敗するか、Kotlin を解析しないまま成功する。CodeQL の既定の設定は Gradle のキャッシュを
// 前の回から復元するので、CodeQL のビルドではビルドキャッシュを使わない。
// buildSrc と、pluginManagement の includeBuild は別のビルドなので、ここでは切れない (キャッシュから戻ることがある)。
if (providers.environmentVariablesPrefixedBy("CODEQL_").get().isNotEmpty()) {
    // settings.gradle.kts の後ろで buildCache を設定していても効くように、評価が終わってから切る。
    // gradle.startParameter で切る方法は Gradle 9.8 から非推奨
    gradle.settingsEvaluated {
        buildCache {
            local {
                isEnabled = false
            }
            remote?.isEnabled = false
        }
    }
}
