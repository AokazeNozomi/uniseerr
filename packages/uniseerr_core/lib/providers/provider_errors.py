"""Only public failure codes may cross the worker boundary."""


class ProviderError(Exception):
    pass
