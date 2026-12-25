# Keep test events and the timing summary. The full build log is replayed on failure.
/^(Test [Ss]uite |◇ Test run started|Build Timing Summary)/ { detail = 1 }
detail || /^(Resolve Package Graph|Resolved source packages:|CreateBuildDescription|Testing started|note: [0-9]+ hits? \/ |\*\*)/ || /: (error|warning): / {
    print
    fflush()
    next
}
/^(CompileC|SwiftCompile|SwiftEmitModule|SwiftExplicitDependencyGeneratePcm|Ld) / {
    if (++tasks == 1 || tasks % 100 == 0) {
        target = match($0, /\(in target [^)]*\)$/) ? substr($0, RSTART) : ""
        print "Build task", tasks, $1, target
        fflush()
    }
}
