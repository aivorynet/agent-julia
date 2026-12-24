using Test
using HTTP
using JSON3
using Sockets
using AIVoryMonitor
const AM = AIVoryMonitor

@testset "AIVoryMonitor" begin
    # Verify module file exists and is parseable
    module_file = joinpath(@__DIR__, "..", "src", "AIVoryMonitor.jl")
    @test isfile(module_file)
    @test filesize(module_file) > 0
end

@testset "secrets are removed" begin
    input = Dict("message" => "postgres://u:hunter2@h password=hunter2", "password" => "hunter2",
                 "vars" => Dict("x" => Dict("name" => "api_key", "type" => "String", "value" => "hunter2")))
    output = JSON3.write(AM.scrub(input))
    @test !occursin("hunter2", output)
    @test input["password"] == "hunter2"
end

free_port() = (server = listen(IPv4(127, 0, 0, 1), 0); port = getsockname(server)[2]; close(server); Int(port))
connection(port) = AM.BackendConnection(AM.AgentConfig(api_key="test-key", backend_url="ws://127.0.0.1:$port/ws/agent"))

@testset "flush with a dead backend returns false in time" begin
    conn = connection(free_port())
    AM.connect!(conn)
    AM.send!(conn, "exception", Dict("message" => "lost"))
    elapsed = @elapsed sent = AM.flush_connection!(conn, 0.5)
    @test !sent
    @test elapsed < 2
    AM.disconnect!(conn)
end

@testset "error captured during an outage arrives later" begin
    port = free_port()
    conn = connection(port)
    AM.connect!(conn)
    AM.send!(conn, "exception", Dict("message" => "during-outage"))
    received = String[]
    server = HTTP.WebSockets.listen!("127.0.0.1", port) do ws
        for msg in ws
            push!(received, String(msg))
            occursin("\"register\"", msg) && HTTP.WebSockets.send(ws, "{\"type\":\"registered\",\"payload\":{}}")
        end
    end
    @test AM.flush_connection!(conn, 20)
    timedwait(() -> length(received) >= 2, 5.0)
    @test any(m -> occursin("during-outage", m), received)
    AM.disconnect!(conn)
    close(server)
end
