# Fixed cells for validating recording without a model API.
print(robot.state())
robot.look('all', tile=True)
robot.wait(3)
print(robot.state())
