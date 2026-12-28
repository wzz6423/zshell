#!/usr/bin/env python3
"""Exercise project indexing against real Git, filesystem aliases, and FuzzyMatch."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]

HARNESS = r'''
import Foundation
@main struct Harness {
 static func main() async throws {
  let fm=FileManager.default
  let root=URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
  defer { try? fm.removeItem(at:root) }
  let gitRoot=root.appendingPathComponent("gitA"), plainRoot=root.appendingPathComponent("plainB"), homeRoot=root.appendingPathComponent("home")
  for path in [gitRoot,plainRoot,homeRoot,gitRoot.appendingPathComponent("src"),gitRoot.appendingPathComponent("sub"),plainRoot.appendingPathComponent(".git/objects")] { try fm.createDirectory(at:path,withIntermediateDirectories:true) }
  func write(_ path:URL,_ value:String="fixture") throws { try Data(value.utf8).write(to:path) }
  try write(gitRoot.appendingPathComponent(".gitignore"),"ignored.log\n")
  try write(gitRoot.appendingPathComponent("src/main.swift"))
  try write(gitRoot.appendingPathComponent("space newline\nname.swift"))
  try write(gitRoot.appendingPathComponent("sub/common.swift"))
  try write(gitRoot.appendingPathComponent("README.md"))
  try write(gitRoot.appendingPathComponent("ignored.log"))
  try write(plainRoot.appendingPathComponent("main.swift"))
  try write(plainRoot.appendingPathComponent("guide.txt"))
  try write(plainRoot.appendingPathComponent(".git/objects/dummy"))
  let markedPaths=["\u{0301}quartz.txt", "\u{0903}quartz.md", "\u{200D}quartz.log", "\u{FE0F}dir/quartz.swift"]
  for path in markedPaths {
   let file=plainRoot.appendingPathComponent(path)
   try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
   try write(file)
  }
  let excludedDirs=["node_modules",".build","dist","target","vendor","DerivedData","Pods",".venv","__pycache__",".cache"]
  for dir in excludedDirs {
   let dirURL=plainRoot.appendingPathComponent(dir)
   try fm.createDirectory(at:dirURL,withIntermediateDirectories:true)
   try write(dirURL.appendingPathComponent("excluded-\(dir).swift"))
  }
  try fm.createDirectory(at:plainRoot.appendingPathComponent("sub"),withIntermediateDirectories:true)
  try write(plainRoot.appendingPathComponent("dist-regular.txt"))
  try write(plainRoot.appendingPathComponent("sub/dist"))
  let runner=GitCommandRunner()
  let initialized=await runner.run(["init","-q"],in:gitRoot.path); precondition(initialized.status==0)
  let symlinkTarget=gitRoot.appendingPathComponent("src/main.swift")
  let trackedLink=gitRoot.appendingPathComponent("zzz-main-link.swift")
  try fm.createSymbolicLink(at:trackedLink,withDestinationURL:symlinkTarget)
  let staged=await runner.run(["add","--",".gitignore","src/main.swift","space newline\nname.swift","sub/common.swift","zzz-main-link.swift"],in:gitRoot.path); precondition(staged.status==0)
  let alias=root.appendingPathComponent("gitAlias"); try fm.createSymbolicLink(at:alias,withDestinationURL:gitRoot)
  var checks=0
  func check(_ value:Bool) { precondition(value, "failed check \(checks + 1)"); checks += 1 }
  func searchRoot(_ url:URL, name:String) -> ProjectFileSearchRoot { ProjectFileSearchRoot(projectID:UUID(),projectName:name,root:url.path,homeDirectory:homeRoot.path)! }
  check(ProjectFileSearchRoot(projectID:UUID(),projectName:"Home",root:homeRoot.path,homeDirectory:homeRoot.path)==nil)
  check(ProjectFileSearchRoot(projectID:UUID(),projectName:"Missing",root:root.appendingPathComponent("missing").path,homeDirectory:homeRoot.path)==nil)
  let roots=[searchRoot(gitRoot,name:"Git"),searchRoot(alias,name:"Alias"),searchRoot(gitRoot.appendingPathComponent("sub"),name:"Nested"),searchRoot(plainRoot,name:"Plain")]
  check(ProjectFileSearch.canonicalRoots(roots).count==3)
  let files=await ProjectFileSearch.index(roots:roots)
  let plainFiles=files.filter { $0.projectName=="Plain" }
  check(Set(plainFiles.map(\.relativePath))==Set(markedPaths + ["main.swift", "guide.txt", "dist-regular.txt", "sub/dist"]))
  check(!plainFiles.contains { $0.name.hasPrefix("excluded-") })
  check(files.count==9 + markedPaths.count)
  check(!files.contains { $0.name=="zzz-main-link.swift" })
  let markedMatches=await ProjectFileSearch.search("quartz",in:files)
  check(Set(markedMatches.map(\.file.relativePath))==Set(markedPaths))
  check(markedMatches.allSatisfy { $0.file.absolutePath == $0.file.projectRoot + "/" + $0.file.relativePath })
  check(Set(files.map(\.canonicalAbsolutePath)).count==files.count)
  check(!files.contains { $0.name=="ignored.log" || $0.relativePath.hasPrefix(".git/") })
  check(files.contains { $0.relativePath=="space newline\nname.swift" })
  let matches=await ProjectFileSearch.search("main",in:files)
  check(matches.count==2)
  check(Set(matches.map(\.file.projectRoot)).count==2)
  check(matches.allSatisfy { $0.file.name=="main.swift" })
  let limited=await ProjectFileSearch.search("swift",in:files,limit:1)
  check(limited.count==1)
  let empty=await ProjectFileSearch.search("  ",in:files)
  check(empty.isEmpty)
  let cancel=Task { await ProjectFileSearch.index(roots:roots) }; cancel.cancel()
  let cancelled=await cancel.value
  check(cancelled.isEmpty)
  print("Project file search: real Git and filesystem, \(checks) assertions passed")
 }
}
'''

THREAD_HARNESS = r'''
import Foundation
@main struct ThreadHarness {
 @MainActor static func main() async {
  let id = UUID()
  let files = [
   ProjectFileSearchItem(
    projectID: id, projectName: "P", projectRoot: "/tmp/p",
    name: "main.swift", relativePath: "a/main.swift",
    absolutePath: "/tmp/p/a/main.swift", canonicalAbsolutePath: "/tmp/p/a/main.swift"
   ),
   ProjectFileSearchItem(
    projectID: id, projectName: "P", projectRoot: "/tmp/p",
    name: "main.swift", relativePath: "b/main.swift",
    absolutePath: "/tmp/p/b/main.swift", canonicalAbsolutePath: "/tmp/p/b/main.swift"
   ),
  ]
  precondition(Thread.isMainThread)
  let matches = await ProjectFileSearch.search("main", in: files)
  precondition(matches.count == 2)
  print("searched \(matches.count)")
 }
}
'''

COMPARE_INTERPOSER = r'''
#include <CoreFoundation/CoreFoundation.h>
#include <pthread.h>
#include <stdio.h>
static int main_calls = 0;
static int bg_calls = 0;
static CFComparisonResult hook_compare(CFStringRef a, CFStringRef b, CFRange r, CFStringCompareFlags f, CFLocaleRef l) {
    if (pthread_main_np()) main_calls++; else bg_calls++;
    return CFStringCompareWithOptionsAndLocale(a, b, r, f, l);
}
__attribute__((used)) static const struct {
    const void *replacement;
    const void *original;
} compare_interpose __attribute__((section("__DATA,__interpose"))) = {
    (const void *)&hook_compare, (const void *)&CFStringCompareWithOptionsAndLocale,
};
__attribute__((destructor)) static void report_compare(void) {
    fprintf(stderr, "cmp-stats %d %d\n", main_calls, bg_calls);
}
'''


class ProjectFileSearchTests(unittest.TestCase):
    def test_real_project_roots_and_search(self):
        with tempfile.TemporaryDirectory(prefix="zshell-project-search-") as directory:
            package = Path(directory)
            sources = package / "Sources" / "Harness"
            sources.mkdir(parents=True)
            for name in ("ProjectFileSearch.swift", "GitProxy.swift", "GitCommandRunner.swift"):
                shutil.copy2(REPO / "mac" / "zshell" / name, sources / name)
            (sources / "Harness.swift").write_text(HARNESS)
            fuzzy_path = str(REPO / "mac" / "Vendor" / "FuzzyMatch")
            (package / "Package.swift").write_text(
                "// swift-tools-version: 6.0\n"
                "import PackageDescription\n"
                'let package = Package(name: "ProjectSearchRegression", '
                'platforms: [.macOS(.v14)], '
                f'dependencies: [.package(path: "{fuzzy_path}")], '
                'targets: [.executableTarget(name: "Harness", dependencies: '
                '[.product(name: "FuzzyMatch", package: "FuzzyMatch")])])\n'
            )
            result = subprocess.run(
                [
                    "swift", "run", "--package-path", str(package),
                    "--scratch-path", str(package / "build"), "Harness",
                    str(package / "fixture"),
                ],
                text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                timeout=120,
            )
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("18 assertions passed", result.stdout)

    def test_search_runs_off_main_thread_under_nonisolated_nonsending_by_default(self):
        with tempfile.TemporaryDirectory(prefix="zshell-project-search-thread-") as directory:
            tmp = Path(directory)
            fuzzy_sources = sorted((REPO / "mac/Vendor/FuzzyMatch/Sources/FuzzyMatch").rglob("*.swift"))
            binary = tmp / "thread-probe"
            fuzzy_obj = tmp / "FuzzyMatch.o"
            subprocess.run([
                "xcrun", "swiftc", "-whole-module-optimization", "-emit-module", "-emit-object",
                "-module-name", "FuzzyMatch", "-emit-module-path", str(tmp / "FuzzyMatch.swiftmodule"),
                "-module-cache-path", str(tmp / "modules"),
                *fuzzy_sources, "-o", fuzzy_obj,
            ], check=True, timeout=120)
            probe = tmp / "ThreadHarness.swift"
            probe.write_text(THREAD_HARNESS)
            subprocess.run([
                "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                "-default-isolation", "MainActor",
                "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
                "-module-cache-path", str(tmp / "modules"),
                "-I", str(tmp), fuzzy_obj,
                *(REPO / "mac/zshell" / name for name in ("ProjectFileSearch.swift", "GitProxy.swift", "GitCommandRunner.swift")),
                probe, "-o", binary,
            ], check=True, timeout=120)
            interposer = tmp / "compare.c"
            interposer.write_text(COMPARE_INTERPOSER)
            dylib = tmp / "compare.dylib"
            subprocess.run([
                "xcrun", "clang", "-dynamiclib", "-Wall", "-Werror",
                str(interposer), "-framework", "CoreFoundation", "-o", str(dylib),
            ], check=True, timeout=60)
            env = dict(os.environ, DYLD_INSERT_LIBRARIES=str(dylib))
            completed = subprocess.run([str(binary)], env=env, text=True, capture_output=True, timeout=30)
            self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
            stats = next(line for line in completed.stderr.splitlines() if line.startswith("cmp-stats "))
            main_calls, bg_calls = map(int, stats.split()[1:])
            self.assertEqual(main_calls, 0, f"search tie-break ran on main thread: {stats}")
            self.assertGreater(bg_calls, 0, f"expected background comparison calls: {stats}")


if __name__ == "__main__":
    unittest.main(verbosity=2)
