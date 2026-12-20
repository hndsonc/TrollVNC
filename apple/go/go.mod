module github.com/nekohasekai/open-screen-sharing/trollvnc-apple

go 1.26.0

require github.com/nekohasekai/open-screen-sharing v0.0.0

require (
	github.com/sagernet/sing v0.9.5-0.20260917142815-f37989cadbf0 // indirect
	golang.org/x/sys v0.48.0 // indirect
)

// The Open Screen Sharing rfb/media packages are NOT vendored in this repo.
// apple/build-apple.sh fetches nekohasekai/open-screen-sharing at the pinned
// tag, copies internal/{rfb,bgra,gss,outbox} into apple/gen/oss with its own
// go.mod, and this replace directive points at that generated tree.
replace github.com/nekohasekai/open-screen-sharing => ../gen/oss
