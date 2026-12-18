// Reference copies of Drome's change to SpotiFLAC's Go backend (package
// backend). They only build inside SpotiFLAC's source tree, where Metadata
// and the providers live. Being a module of their own keeps them out of
// `go test ./...` in server/. The Docker image applies the same behaviour
// through patches/patch_spotiflac_amazon_finalize.py.
module spotiflac-backend-patch

go 1.26
