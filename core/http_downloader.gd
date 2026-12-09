extends Node

## Downloads a URL, following redirects. Godot's HTTPRequest doesn't follow
## them, and both broth (butler) and GitHub (umu) answer downloads with one.

const HTTP_OK := 200
const HTTP_REDIRECT_CODES: Array[int] = [301, 302, 303, 307, 308]
const LOCATION_HEADER_PREFIX := "location:"
const MAX_REDIRECTS := 5

var logger: Logger


## Returns the response body, or an empty array when the request failed.
func download(url: String, timeout_sec: float) -> PackedByteArray:
	var current_url := url
	for redirect_count in MAX_REDIRECTS + 1:
		var response := await _http_get(current_url, timeout_sec)
		var result: int = response[0]
		var response_code: int = response[1]
		if result == HTTPRequest.RESULT_SUCCESS and response_code == HTTP_OK:
			return response[3]
		var redirect_url := _redirect_location(response)
		if redirect_url == "":
			logger.error("Download of " + current_url + " failed (result " + str(result) + ", HTTP " + str(response_code) + ")")
			return PackedByteArray()
		logger.info("Download of " + url + " redirected (HTTP " + str(response_code) + ")")
		current_url = redirect_url
	logger.error("Download of " + url + " failed: more than " + str(MAX_REDIRECTS) + " redirects")
	return PackedByteArray()


## [result, response_code, headers, body], like HTTPRequest.request_completed.
func _http_get(url: String, timeout_sec: float) -> Array:
	var http := HTTPRequest.new()
	http.timeout = timeout_sec
	add_child(http)
	var response: Array = [HTTPRequest.RESULT_CANT_CONNECT, 0, PackedStringArray(), PackedByteArray()]
	if http.request(url) == OK:
		response = await http.request_completed
	else:
		logger.error("Unable to request " + url)
	http.queue_free()
	return response


## The Location of a redirect response, or "" for any other response.
func _redirect_location(response: Array) -> String:
	if response[0] != HTTPRequest.RESULT_SUCCESS or not int(response[1]) in HTTP_REDIRECT_CODES:
		return ""
	for header in response[2]:
		if header.to_lower().begins_with(LOCATION_HEADER_PREFIX):
			return header.substr(LOCATION_HEADER_PREFIX.length()).strip_edges()
	return ""
