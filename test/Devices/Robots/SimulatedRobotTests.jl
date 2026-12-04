@testitem "SimulatedRobot" begin
  using Unitful

  r_params = SimulatedRobotParams(coordinateSystem=ScannerCoordinateSystem("y,x,-z", [0,0,50]u"mm"), movementOrder="zyx")
  rob = SimulatedRobot(deviceID="simRob", params=r_params, dependencies=Dict{String, Union{Device, Missing}}())

  @test state(rob)==:INIT
  @test getPosition(rob)==[0,0,0]u"mm"
  @test dof(rob)==3

  @test namedPositions(rob)["origin"]==[0,0,0]u"mm"
  @test collect(keys(namedPositions(rob))) == ["origin"]

  setup(rob)
  @test state(rob)==:DISABLED
  @test_throws RobotStateError moveAbs(rob, RobotCoords([1,1,1]u"mm"))
  @test_throws RobotExplicitCoordinatesError moveAbs(rob, [1,1,1]u"mm")
  @test_throws RobotStateError setup(rob)

  @test !isReferenced(rob)
  enable(rob)
  @test_throws RobotReferenceError moveAbs(rob, RobotCoords([1,1,1]u"mm"))
  @test_throws RobotReferenceError gotoPos(rob, "origin")
  @test_throws RobotAxisRangeError moveRel(rob, RobotCoords([1,0,0]u"m")) # out of range for axis 1
  @test_throws RobotAxisRangeError moveRel(rob, RobotCoords([0,0,1]u"m")) # out of range for axis 3
  @test_throws RobotAxisRangeError moveRel(rob, ScannerCoords([450,0,0]u"mm")) # out of range for axis 2

  @test_logs (:warn, "Performing relative movement in unreferenced state, cannot validate coordinates! Please proceed carefully and perform only movements which are safe!") moveRel(rob, RobotCoords([10,0,0]u"mm"))

  doReferenceDrive(rob)
  @test isReferenced(rob)
  moveAbs(rob, RobotCoords([1,1,1]u"mm"))
  teachNamedPosition(rob, "pos1")
  @test issetequal(keys(namedPositions(rob)), ["origin", "pos1"])

  moveAbs(rob, RobotCoords([2u"mm",2u"mm",2u"mm"]))
  teachNamedPosition(rob, "pos2")
  gotoPos(rob, "pos1")
  @test getPosition(rob) == [1,1,1]u"mm"

  moveAbs(rob, RobotCoords([1,1,1]u"mm"), 10u"mm/s")
  @test_throws RobotDOFError moveAbs(rob, RobotCoords([1,1]u"mm"))
  reset(rob)
  @test state(rob)==:INIT

  setup(rob)
  enable(rob)
  moveAbs(rob, RobotCoords([0,0,0]u"mm"))
  @test getPosition(rob) == [0,0,0]u"mm"
  moveAbs(rob, ScannerCoords([0,0,0]u"mm"))
  @test getPosition(rob) == scannerCoordOrigin(rob)
  @test getPositionScannerCoords(rob) == [0,0,0]u"mm"

  moveRel(rob, RobotCoords([1,0,0]u"mm"))
  @test getPositionScannerCoords(rob) == scannerCoordAxes(rob)[1,:] * u"mm"

  moveAbs(rob, ScannerCoords([0,0,0]u"mm"))
  moveRel(rob, RobotCoords([0,0,1]u"mm"))
  @test getPositionScannerCoords(rob) == scannerCoordAxes(rob)[3,:] * u"mm"

  moveAbs(rob, ScannerCoords([0,0,0]u"mm"))
  moveRel(rob, ScannerCoords([0,1,0]u"mm"))
  @test getPosition(rob) == scannerCoordOrigin(rob) + scannerCoordAxes(rob)[:,2] * u"mm"

  @testset "States" begin
    rob = SimulatedRobot(deviceID="simRob", params=SimulatedRobotParams(waitTime=0u"s"), dependencies=Dict{String, Union{Device, Missing}}())
    @test_throws "robot 'simRob' has to be in state DISABLED to perform the desired action. It was in state INIT instead." enable(rob)
    @test_throws RobotStateError disable(rob)
    setup(rob)
    @test disable(rob) == :DISABLED
    @test_throws "has to be in state READY" doReferenceDrive(rob)
    enable(rob)
    @test enable(rob) == :READY
    disable(rob)
    @test state(rob) == :DISABLED

    @test RobotState(:READY) == MPIMeasurements.READY
    @test MPIMeasurements.READY == 2
    @test !(MPIMeasurements.READY == :FOO)
    @test_throws "invalid value for Enum RobotState: FOO" RobotState(:FOO)
  end

  @testset "Moves and named positions" begin
    params = SimulatedRobotParams(defaultVelocity=[1000, 1000, 1000]u"mm/s", waitTime=0u"s")
    rob = SimulatedRobot(deviceID="simRob", params=params, dependencies=Dict{String, Union{Device, Missing}}())
    setup(rob)
    enable(rob)
    doReferenceDrive(rob)

    moveAbs(rob, 10u"mm", 20u"mm", 30u"mm")
    @test getPosition(rob) == [10, 20, 30]u"mm"
    moveRel(rob, 1u"mm", 2u"mm", 3u"mm")
    @test getPosition(rob) == [11, 22, 33]u"mm"
    moveRel(rob, [-1, -2, -3]u"mm", 1000u"mm/s")
    @test getPosition(rob) == [10, 20, 30]u"mm"

    # Rejected moves leave the robot where and as it was
    @test_throws "is out of the axis range" moveAbs(rob, [600, 0, 0]u"mm")
    @test_throws RobotAxisRangeError moveRel(rob, [-20, 0, 0]u"mm")
    @test_throws "coordinates included 2 axes, but robot 'simRob' has 3 degrees-of-freedom" moveRel(rob, [1, 1]u"mm")
    @test getPosition(rob) == [10, 20, 30]u"mm"
    @test state(rob) == :READY

    moveRobotOrigin(rob)
    @test getPosition(rob) == [0, 0, 0]u"mm"
    moveAbs(rob, [10, 20, 30]u"mm")
    moveScannerOrigin(rob)
    @test getPosition(rob) == [0, 0, 0]u"mm"

    @test namedPosition(rob, "origin").data == [0, 0, 0]u"mm"
    moveAbs(rob, [5, 5, 5]u"mm")
    teachNamedPosition(rob, "pos")
    @test_throws "the desired position name pos is already defined for robot 'simRob'" teachNamedPosition(rob, "pos")
    moveAbs(rob, [6, 6, 6]u"mm")
    teachNamedPosition(rob, "pos", override=true)
    @test namedPositions(rob)["pos"] == [6, 6, 6]u"mm"
    @test_throws "the desired position unknown is not defined for robot 'simRob'" gotoPos(rob, "unknown")

    # Without a "park" position, parking moves to the robot origin
    movePark(rob)
    @test getPosition(rob) == [0, 0, 0]u"mm"
    namedPositions(rob)["park"] = [1, 2, 3]u"mm"
    movePark(rob)
    @test getPosition(rob) == [1, 2, 3]u"mm"

    exported = mktemp() do path, io
      redirect_stdout(() -> exportNamedPositions(rob), io)
      close(io)
      read(path, String)
    end
    @test contains(exported, "[Devices.simRob.namedPositions]")
    @test contains(exported, "pos = [\"6.0 mm\", \"6.0 mm\", \"6.0 mm\", ")
  end

  @testset "Coordinate conversion" begin
    params = SimulatedRobotParams(coordinateSystem=ScannerCoordinateSystem("y,x,-z", [0,0,50]u"mm"))
    rob = SimulatedRobot(deviceID="simRob", params=params, dependencies=Dict{String, Union{Device, Missing}}())
    scannerPos = ScannerCoords([1, 2, 3]u"mm")
    robotPos = toRobotCoords(rob, scannerPos)
    @test robotPos isa RobotCoords
    @test MPIMeasurements.toScannerCoords(rob, robotPos).data ≈ scannerPos.data
    @test toRobotCoords(rob, robotPos) === robotPos
    @test MPIMeasurements.useExplicitCoordinates(rob)
    @test !MPIMeasurements.useExplicitCoordinates(SimulatedRobot(deviceID="simRob", params=SimulatedRobotParams(), dependencies=Dict{String, Union{Device, Missing}}()))
  end

  @testset "Collision checks" begin
    cmParams = SimpleBoreCollisionModuleParams(scannerDiameter=200u"mm", objGeometry=Circle(name="sample", diameter=10u"mm"), minMaxBoreAxis=[-300u"mm", Inf*u"mm"])
    cm = SimpleBoreCollisionModule(deviceID="cm", params=cmParams, dependencies=Dict{String, Union{Device, Missing}}())
    @test checkCoords(cm, [0 0 0; 0 150 0]u"mm") == [true, false]
    @test_throws "The CollisionModule is defined on scanner coordinates!" checkCoords(cm, RobotCoords([0, 0, 0]u"mm"))

    params = SimulatedRobotParams(defaultVelocity=[1000, 1000, 1000]u"mm/s", axisRange=[[-300, 300], [-300, 300], [-300, 300]]u"mm", waitTime=0u"s")
    rob = SimulatedRobot(deviceID="simRob", params=params, dependencies=Dict{String, Union{Device, Missing}}("cm" => cm))
    @test checkPosition(rob, ScannerCoords([0, 0, 0]u"mm"))
    @test !checkPosition(rob, ScannerCoords([0, 150, 0]u"mm")) # outside of the bore
    @test !checkPosition(rob, RobotCoords([-301, 0, 0]u"mm")) # beyond the end of the bore axis

    setup(rob)
    enable(rob)
    doReferenceDrive(rob)
    @test_throws "is not safe to move to!" moveAbs(rob, RobotCoords([0, 150, 0]u"mm"))
    @test_throws RobotSafetyError moveRel(rob, RobotCoords([0, 0, 150]u"mm"))
    @test getPosition(rob) == [0, 0, 0]u"mm"
    @test state(rob) == :READY
    moveAbs(rob, RobotCoords([0, 40, 0]u"mm"))
    @test getPosition(rob) == [0, 40, 0]u"mm"

    # Without a collision module, every position is allowed
    robNoCM = SimulatedRobot(deviceID="simRob", params=params, dependencies=Dict{String, Union{Device, Missing}}())
    @test (@test_logs (:warn, "No valid CollisionModule defined as a dependency for robot simRob, cant check movement") checkPosition(robNoCM, ScannerCoords([0, 150, 0]u"mm")))
  end
end
