using Argus.SensorService;

// Windows Service host for the Argus sensor pipe (ADR-0005). Runs as
// LocalSystem; the pipe it exposes is ACL-restricted to authenticated local
// users. `sc create ArgusSensorService binPath= "<exe path>"` (the Inno Setup
// script does this at install time) or `dotnet run` during development.
//
// AddWindowsService() switches in the WindowsServiceLifetime and EventLog
// logging provider automatically when the process runs as a service.

var builder = Host.CreateApplicationBuilder(args);

builder.Services.AddWindowsService(options =>
{
    options.ServiceName = "ArgusSensorService";
});

builder.Services.AddHostedService<SensorPipeWorker>();

var host = builder.Build();
host.Run();
