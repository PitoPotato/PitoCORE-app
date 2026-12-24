class ApiError(Exception):
    """An error the app may show. `code` is stable; `message` is for people."""

    def __init__(self, status, code, message):
        super().__init__(message)
        self.status, self.code, self.message = status, code, message


def bad(message, code='bad_request'):
    return ApiError(400, code, message)


def missing(message):
    return ApiError(404, 'not_found', message)
