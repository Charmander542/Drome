package main

import (
	"context"
	"net/http"
)

func withRequestUser(r *http.Request, user string) *http.Request {
	return r.WithContext(context.WithValue(r.Context(), userContextKey, user))
}
