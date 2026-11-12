extends RefCounted

## Names of the itch.io plugin settings in OpenGamepadUI's settings file.

const SECTION := "plugin.itch"
const LOGIN_METHOD := "login_method"
const API_KEY := "api_key"
const USERNAME := "username"
## Hide games that don't list the current OS among their platforms.
const FILTER_UNSUPPORTED := "filter_unsupported"
const SHOW_PURCHASES := "show_purchases"
## Collection id (as a String) -> true, for collections hidden from the library.
const HIDDEN_COLLECTIONS := "hidden_collections"

enum LOGIN_METHODS {
	API_KEY,
	PASSWORD,
}
