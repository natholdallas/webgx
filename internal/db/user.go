package db

import (
	"sync"

	"github.com/natholdallas/natools4go/orms"
	"github.com/natholdallas/natools4go/pwd"
	"github.com/natholdallas/natools4go/rands"
	"gorm.io/gorm"
)

// dummyHash burns the same argon2 work for unknown usernames so login timing
// does not reveal whether the account exists.
var dummyHash = sync.OnceValue(func() string { return pwd.MustHash(rands.Char(32)) })

type User struct {
	orms.Model[uint]
	Username     string       `gorm:"column:username;size:50;unique;comment:Username" json:"username"` // Username
	Password     string       `gorm:"column:password;size:255;comment:Password" json:"-"`              // Password
	Avatar       string       `gorm:"column:avatar;size:512;comment:Avatar URL" json:"avatar"`         // Avatar URL
	GoogleInfo   GoogleInfo   `gorm:"embedded;embeddedPrefix:google_" json:"-"`                        // Google login info
	GitHubInfo   GitHubInfo   `gorm:"embedded;embeddedPrefix:github_" json:"-"`                        // GitHub login info
	TelegramInfo TelegramInfo `gorm:"embedded;embeddedPrefix:telegram_" json:"-"`                      // Telegram login info
} //	@name	User

// GoogleInfo holds the Google login bindings (columns prefixed google_).
type GoogleInfo struct {
	Email  *string `gorm:"column:email;unique;size:256;comment:Google email" json:"email"` // Google email
	Name   *string `gorm:"column:name;size:256;comment:Google display name" json:"name"`   // Google display name
	Avatar *string `gorm:"column:avatar;size:256;comment:Google avatar URL" json:"avatar"` // Google avatar URL
} //	@name	GoogleInfo

// GitHubInfo holds the GitHub login bindings (columns prefixed github_).
type GitHubInfo struct {
	ID     *string `gorm:"column:id;unique;size:64;comment:GitHub user ID" json:"id"`      // GitHub user ID
	Name   *string `gorm:"column:name;size:256;comment:GitHub display name" json:"name"`   // GitHub display name
	Avatar *string `gorm:"column:avatar;size:256;comment:GitHub avatar URL" json:"avatar"` // GitHub avatar URL
	Email  *string `gorm:"column:email;size:256;comment:GitHub email" json:"email"`        // GitHub email
} //	@name	GitHubInfo

// TelegramInfo holds the Telegram login bindings (columns prefixed telegram_).
type TelegramInfo struct {
	ID     *string `gorm:"column:id;unique;size:256;comment:Telegram user ID" json:"id"`     // Telegram user ID
	Name   *string `gorm:"column:name;size:256;comment:Telegram display name" json:"name"`   // Telegram display name
	Avatar *string `gorm:"column:avatar;size:256;comment:Telegram avatar URL" json:"avatar"` // Telegram avatar URL
} //	@name	TelegramInfo

// FindUserByGoogle returns the user bound to the given Google email.
func FindUserByGoogle(tx *gorm.DB, email string) (User, error) {
	return orms.First[User](tx, "google_email = ?", email)
}

// FindUserByGitHub returns the user bound to the given GitHub numeric ID.
func FindUserByGitHub(tx *gorm.DB, id string) (User, error) {
	return orms.First[User](tx, "github_id = ?", id)
}

// FindUserByTelegram returns the user bound to the given Telegram numeric ID.
func FindUserByTelegram(tx *gorm.DB, id string) (User, error) {
	return orms.First[User](tx, "telegram_id = ?", id)
}

func AuthUser(tx *gorm.DB, username, password string) (User, error) {
	v, err := orms.First[User](tx, "username = ?", username)
	if err != nil {
		pwd.Verify(password, dummyHash())
		return v, err
	}
	if !pwd.Verify(password, v.Password) {
		return v, gorm.ErrRecordNotFound
	}
	return v, nil
}
