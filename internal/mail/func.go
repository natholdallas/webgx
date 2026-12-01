package mail

import (
	"bytes"
	"crypto/rand"
	"fmt"
	"math/big"

	"webgx/internal/conf"
)

// VerificationCodeTPL builds a verification-code message using DefaultStyle.
func VerificationCodeTPL(name, email, code string) *Message {
	return verificationCodeMessage(DefaultStyle, name, email, code)
}

// VerificationCodeStyledTPL builds a verification-code message using the given
// style. An unknown style falls back to DefaultStyle.
func VerificationCodeStyledTPL(style Style, name, email, code string) *Message {
	return verificationCodeMessage(style, name, email, code)
}

// verificationCodeMessage renders the style's template into an HTML message.
func verificationCodeMessage(style Style, name, email, code string) *Message {
	tpl, ok := verificationCodeTpls[style]
	if !ok {
		tpl = verificationCodeTpls[DefaultStyle]
	}
	var body bytes.Buffer
	bodyErr := tpl.Execute(&body, map[string]string{
		"Name":    name,
		"Code":    code,
		"AppName": conf.App.Name,
	})
	if bodyErr != nil {
		body.Reset()
	}
	m := NewMessage([]string{email}, "Verification Code")
	m.SetBodyHTML(body.String())
	return m
}

// GenerateVerificationCode returns a cryptographically random 6-digit code.
func GenerateVerificationCode() string {
	n, err := rand.Int(rand.Reader, big.NewInt(900000))
	if err != nil {
		return "000000"
	}
	return fmt.Sprintf("%06d", n.Int64()+100000)
}
