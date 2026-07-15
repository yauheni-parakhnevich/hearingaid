import RecorderCore

// Test registry. Each task appends its suite call here before finishTests().
// Suites are defined in sibling files (e.g. ConfigTests.swift).

configTests()
whisperOutputTests()
finishTests()
