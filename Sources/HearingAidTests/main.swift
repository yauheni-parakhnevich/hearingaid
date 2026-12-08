import HearingAidCore

// Test registry. Each task appends its suite call here before finishTests().
// Suites are defined in sibling files (e.g. ConfigTests.swift).

configTests()
whisperOutputTests()
clockTests()
transcriptMergerTests()
controlProtocolTests()
launchAgentTests()
recordingSessionTests()
recordingFolderTests()
postProcessorTests()
sampleRateFixTests()
rateAdaptingWriterTests()
wavRepairTests()
languageDetectorTests()
summarizerTests()
liveFrameTests()
frameQueueTests()
pcm16ConverterTests()
audioBroadcasterTests()
liveTapTests()
controlServerSigpipeTests()
finishTests()
