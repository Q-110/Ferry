using Ferry.Core.Protocol;

namespace Ferry.Core.Domain;

/**
 * 可映射为 HTTP 响应的业务错误
 */
public sealed class ApiException : Exception
{
    public ApiException(int statusCode, string code, string message)
        : base(message)
    {
        StatusCode = statusCode;
        Code = code;
    }

    public int StatusCode
    {
        get;
    }

    public string Code
    {
        get;
    }

    public ApiError ToError()
    {
        return new ApiError(Code, Message);
    }
}
