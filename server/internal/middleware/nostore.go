package middleware

import "github.com/gin-gonic/gin"

// NoStore marks every API response as uncacheable. Responses carry tokens
// and ciphertext, and the web client must leave nothing on the machine,
// including in the browser's HTTP cache.
func NoStore() gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		c.Header("Pragma", "no-cache")
		c.Next()
	}
}
