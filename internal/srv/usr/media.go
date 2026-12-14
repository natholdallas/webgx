package usr

import (
	"strings"

	"github.com/gofiber/fiber/v3"
	"github.com/natholdallas/natools4go/fext"
	"github.com/natholdallas/natools4go/orms"

	"webgx/internal/db"
	"webgx/internal/srv/internal"
)

type MediaQueries struct {
	orms.Sorter
	orms.Pagination
}

type MediaPage struct {
	Total   int64      `json:"total"`
	Page    int64      `json:"page"`
	Content []db.Media `json:"content"`
} //	@name	UsrMediaPage

// ListMedia godoc
//
//	@Summary		List my media files
//	@Description	List the signed-in user's media with pagination and sorting.
//	@Tags			usrMedia
//	@ID				usrListMedia
//	@Produce		json
//	@Security		ApiKeyAuth
//	@Param			column	query		string	false	"Sort column, a model field name"
//	@Param			desc	query		bool	false	"Sort descending"
//	@Param			page	query		int		false	"Page number, starting at 1"
//	@Param			size	query		int		false	"Page size, 1-100 (default 20)"
//	@Success		200		{object}	MediaPage
//	@Failure		400		{object}	Fail
//	@Failure		401		{object}	Fail
//	@Router			/usr/api/v1/media [get]
func ListMedia(c fiber.Ctx) error {
	q, err := fext.QueryParser[MediaQueries](c)
	if err != nil {
		return &fext.Fail{Code: internal.InvalidData, Message: err.Error()}
	}
	uid, err := internal.ClaimsID(&jwt, c)
	if err != nil {
		return err
	}
	v := orms.QE[db.Media](db.Tx).
		Where("user_id = ?", uid).
		Scopes(q.Sorter.Scope).
		IPaginate(q.Pagination)
	return c.JSON(v)
}

// UploadMedia godoc
//
//	@Summary		Upload a media file
//	@Description	Upload one media file owned by the signed-in user and return the stored row with its public URL.
//	@Tags			usrMedia
//	@ID				usrUploadMedia
//	@Accept			multipart/form-data
//	@Produce		json
//	@Security		ApiKeyAuth
//	@Param			file	formData	file	true	"File to upload"
//	@Param			kind	formData	string	false	"Media kind: image/video/file (default file)"
//	@Success		200		{object}	db.Media
//	@Failure		400		{object}	Fail
//	@Failure		401		{object}	Fail
//	@Failure		429		{object}	Fail
//	@Failure		500		{object}	Fail
//	@Router			/usr/api/v1/media [post]
func UploadMedia(c fiber.Ctx) error {
	file, err := internal.ParseUploadFile(c)
	if err != nil {
		return err
	}
	uid, err := internal.ClaimsID(&jwt, c)
	if err != nil {
		return err
	}
	kind := internal.Kind(strings.ToLower(c.FormValue("kind")))
	if kind == "" {
		kind = internal.KindOf(file.Filename)
	}
	v, err := internal.SaveFile(c, file, kind, uid)
	if err != nil {
		return err
	}
	return c.JSON(v)
}

// RemoveMedia godoc
//
//	@Summary		Remove my media file
//	@Description	Delete one of the signed-in user's media files. Fails with 403 when another user owns it and 409 when it is in use.
//	@Tags			usrMedia
//	@ID				usrDeleteMedia
//	@Produce		json
//	@Security		ApiKeyAuth
//	@Param			id	path	int	true	"Media ID"
//	@Success		200
//	@Failure		400	{object}	Fail
//	@Failure		401	{object}	Fail
//	@Failure		403	{object}	Fail
//	@Failure		404	{object}	Fail
//	@Failure		409	{object}	Fail
//	@Failure		500	{object}	Fail
//	@Router			/usr/api/v1/media/{id} [delete]
func RemoveMedia(c fiber.Ctx) error {
	id, err := internal.ParseID(c)
	if err != nil {
		return err
	}
	uid, err := internal.ClaimsID(&jwt, c)
	if err != nil {
		return err
	}
	v, err := orms.First[db.Media](db.Tx, id)
	if err != nil {
		return &fext.Fail{Code: internal.RecordNotFound, Status: fiber.StatusNotFound}
	}
	if v.UserID != uid {
		return &fext.Fail{Status: fiber.StatusForbidden}
	}
	if internal.AvatarInUse(v.URL) {
		return &fext.Fail{Status: fiber.StatusConflict, Code: internal.MediaInUse}
	}
	if err := db.RemoveByID(db.Tx, v.ID); err != nil {
		return &fext.Fail{Code: internal.RemoveFailed, System: err}
	}
	return nil
}
